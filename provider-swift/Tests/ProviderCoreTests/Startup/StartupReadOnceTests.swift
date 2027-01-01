import Darwin
import Foundation
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// One full read for the registration and the load of a chosen model
/// (`StartupReadOnce`): which load may take it, when a load still reads in full
/// itself, and that everything refused without the switch stays refused with
/// the same words. Loads of real weights are in `TinyModelLoadTests` below.
@Suite("One full read for the registration and the load")
struct StartupReadOnceTests {
    private static let modelID = "test/read-once"
    private static let part = 1 << 20

    /// Weights of three chunks and a short fourth one, no chunk like another.
    private static func weights(last: UInt8 = 4) -> Data {
        var bytes = Data()
        for value: UInt8 in 1 ... 3 { bytes.append(Data(repeating: value, count: part)) }
        bytes.append(Data(repeating: last, count: 77))
        return bytes
    }

    private static func snapshot(_ sandbox: ModelLoadingSandbox, _ name: String = "model") throws -> URL {
        let directory = try sandbox.makeSnapshot(name)
        try weights().write(to: directory.appendingPathComponent("model.safetensors"))
        return directory
    }

    private static func manifest(_ snapshot: URL) throws -> ModelManifest {
        try ModelLoadingFixtures.catalogManifest(modelID: modelID, snapshot: snapshot)
    }

    /// A loop as a start leaves it before its loads: the model read for the
    /// registration, with or without the switch, and its digest entered.
    private struct Start {
        let loop: ProviderLoop
        let registered: String
        /// Full reads the loads make themselves.
        let own = StartupReadCounter()

        func load(_ snapshot: URL) async throws -> String? {
            try await loop.readWeightsForLoad(modelId: StartupReadOnceTests.modelID, modelPath: snapshot)
        }
    }

    private static func start(
        _ snapshot: URL, _ sandbox: ModelLoadingSandbox, catalog: ManifestCatalog, readOnce: StartupReadOnce?
    ) async throws -> Start {
        let digest = readOnce == nil
            ? WeightHasher.computeHash(snapshotDir: snapshot, modelID: modelID)
            : readOnce?.computeHash(snapshotDir: snapshot, modelID: modelID)
        let registered = try #require(digest)
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(modelID, weightHash: registered)],
            modelHashes: [modelID: registered])
        await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: catalog))
        await loop.setStartupReadOnce(readOnce)
        let start = Start(loop: loop, registered: registered)
        let own = start.own
        await loop.setLoadWeightReaderForTesting { directory, _ in
            own.increment()
            return VerifiedWeightFiles.read(snapshotDir: directory)
        }
        return start
    }

    private static func readOnce(_ hooks: StartupReadOnce.Hooks = .init()) -> StartupReadOnce {
        StartupReadOnce(mode: .fast, hooks: hooks)
    }

    /// A load refused with exactly the words of a start without the switch.
    private static func expectRefusedAsToday(
        _ snapshot: URL, _ sandbox: ModelLoadingSandbox, catalog: () -> ManifestCatalog,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var words: [String] = []
        for once in [nil, Self.readOnce()] {
            let begun = try await Self.start(snapshot, sandbox, catalog: catalog(), readOnce: once)
            await #expect(throws: InferenceError.self, sourceLocation: sourceLocation) { _ = try await begun.load(snapshot) }
            let error = await begun.loop.modelLoadingLastLoadError()
            words.append(try #require(error?.message))
            #expect(await !begun.loop.hasVerifiedWeightFilesForTesting(modelID), sourceLocation: sourceLocation)
            #expect(await begun.loop.liveModelHashForTesting(modelID) == begun.registered, sourceLocation: sourceLocation)
        }
        #expect(words[0] == words[1], sourceLocation: sourceLocation)
    }

    /// A load refused because its own full read may have come from memory.
    private static func expectRefusedAsHeld(
        _ start: Start, _ snapshot: URL, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await #expect(throws: InferenceError.self, sourceLocation: sourceLocation) { _ = try await start.load(snapshot) }
        let refusal = await start.loop.modelLoadingLastLoadError()?.message ?? "none"
        #expect(refusal.contains("macOS still holds its files in memory"), "\(refusal)", sourceLocation: sourceLocation)
        #expect(await !start.loop.hasVerifiedWeightFilesForTesting(modelID), sourceLocation: sourceLocation)
        #expect(await start.loop.liveModelHashForTesting(modelID) == start.registered, sourceLocation: sourceLocation)
    }

    // MARK: - The number

    @Test("1: the kept read gives the number registered today, for one file, several and links; none without files")
    func sameNumber() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let one = try Self.snapshot(sandbox, "one")
        let several = try Self.snapshot(sandbox, "several")
        for name in ["model-00002.safetensors", "tokenizer.json", "vision/tower.safetensors"] {
            let file = several.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: file)
        }
        let linked = try Self.linkedSnapshot(sandbox).snapshot
        for snapshot in [one, several, linked] {
            let readOnce = Self.readOnce()
            let today = try #require(WeightHasher.computeHash(snapshotDir: snapshot))
            #expect(readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID) == today)
            #expect(readOnce.holds(Self.modelID))
        }
        let missing = Self.readOnce()
        let nowhere = sandbox.root.appendingPathComponent("missing")
        #expect(missing.computeHash(snapshotDir: nowhere, modelID: Self.modelID) == nil)
        // What this read can't take is hashed as today, and not kept.
        let unreadable = Self.readOnce(.init(read: { _, _ in nil }))
        #expect(unreadable.computeHash(snapshotDir: one, modelID: Self.modelID) == WeightHasher.computeHash(snapshotDir: one))
        #expect(!missing.holds(Self.modelID) && !unreadable.holds(Self.modelID))
    }

    @Test("a load takes the kept read, reads nothing in full itself and serves the registered number")
    func takesTheKeptRead() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let start = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot)), readOnce: Self.readOnce())
        #expect(try await start.load(snapshot) == start.registered)
        #expect(start.own.value == 0)
        #expect(await start.loop.hasVerifiedWeightFilesForTesting(Self.modelID))
        try await start.loop.confirmStartupRead(modelId: Self.modelID)
        await start.loop.dropVerifiedWeights(Self.modelID)
    }

    // MARK: - Changed files

    @Test("3, 4, 16: any change of a file or of the list of files since that read has the load read in full",
          arguments: ["touched", "exchanged", "link", "restored dates", "shortened", "added", "removed"])
    func changedFilesAreReadInFull(change: String) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let linked: (snapshot: URL, blobs: URL)? = try change == "link" ? Self.linkedSnapshot(sandbox) : nil
        let snapshot = try linked?.snapshot ?? Self.snapshot(sandbox)
        let weights = snapshot.appendingPathComponent("model.safetensors")
        let start = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot)), readOnce: Self.readOnce())
        let files = FileManager.default
        switch change {
        case "touched": try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: weights.path)
        case "exchanged":
            let copy = sandbox.root.appendingPathComponent("copy")
            try Self.weights().write(to: copy)
            _ = try files.replaceItemAt(weights, withItemAt: copy)
        case "link":
            let other = try #require(linked).blobs.appendingPathComponent("other")
            try Self.weights().write(to: other)
            try files.removeItem(at: weights)
            try files.createSymbolicLink(at: weights, withDestinationURL: other)
        case "restored dates": try ModelLoadingFixtures.rewriteKeepingSizeAndTime(weights, with: Self.weights(last: 5))
        case "shortened": try Self.weights().dropLast().write(to: weights)
        case "added": try Data("more".utf8).write(to: snapshot.appendingPathComponent("more.safetensors"))
        default: try files.removeItem(at: snapshot.appendingPathComponent("config.json"))
        }
        if ["touched", "exchanged", "link"].contains(change) {
            // The same bytes: the load's own read finds them right.
            #expect(try await start.load(snapshot) == start.registered)
            await start.loop.dropVerifiedWeights(Self.modelID)
        } else {
            await #expect(throws: InferenceError.self) { _ = try await start.load(snapshot) }
            #expect(await !start.loop.hasVerifiedWeightFilesForTesting(Self.modelID))
        }
        #expect(start.own.value == 1, "\(change)")
        #expect(await start.loop.liveModelHashForTesting(Self.modelID) == start.registered)
    }

    @Test("14, 15: a part loaded later and a small file are checked against that read, byte for byte")
    func laterReadsAreChecked() async throws {
        for name in ["model.safetensors", "config.json"] {
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            let snapshot = try Self.snapshot(sandbox)
            let start = try await Self.start(
                snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot)), readOnce: Self.readOnce())
            let digest = try await start.load(snapshot)
            try await start.loop.confirmStartupRead(modelId: Self.modelID)
            _ = await start.loop.publishLoadedWeights(modelId: Self.modelID, digest: digest)
            let file = snapshot.appendingPathComponent(name)
            let before = try Data(contentsOf: file)
            #expect(try VerifiedWeightRegistry.shared.contents(of: file) == .verified(before))
            var after = before
            after[after.count - 1] ^= 1
            try after.write(to: file)
            #expect(throws: (any Error).self, "\(name)") { _ = try VerifiedWeightRegistry.shared.contents(of: file) }
            await start.loop.dropVerifiedWeights(Self.modelID)
        }
    }

    // MARK: - Who may take it, and how often

    @Test("5: a kept read is given out once; after a refusal the next load reads in full, another model keeps its own")
    func givenOutOnce() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let readOnce = Self.readOnce()
        _ = readOnce.computeHash(snapshotDir: snapshot, modelID: "test/other")
        let refused = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot), reachable: false),
            readOnce: readOnce)
        for reads in 0 ... 1 {
            await #expect(throws: InferenceError.self) { _ = try await refused.load(snapshot) }
            #expect(refused.own.value == reads)
        }
        #expect(readOnce.holds("test/other") && !readOnce.holds(Self.modelID))

        let served = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot)), readOnce: Self.readOnce())
        for reads in 0 ... 1 {
            #expect(try await served.load(snapshot) == served.registered)
            #expect(served.own.value == reads)
            await served.loop.dropVerifiedWeights(Self.modelID)
        }
    }

    @Test("6: nothing is kept for a model outside the plan, after the start, or for a read that ends after it")
    func thrownAway() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let readOnce = Self.readOnce()
        for id in ["a", "b", "c"] { _ = readOnce.computeHash(snapshotDir: snapshot, modelID: id) }
        readOnce.keepOnly(["c", "a", "never read"])
        #expect(readOnce.holds("a") && !readOnce.holds("b") && readOnce.holds("c"))
        let elsewhere = readOnce.take("a", directory: sandbox.root)
        #expect(elsewhere == nil, "another folder")
        readOnce.end()
        #expect(!readOnce.holds("c"))
        #expect(readOnce.computeHash(snapshotDir: snapshot, modelID: "late") == WeightHasher.computeHash(snapshotDir: snapshot))
        #expect(!readOnce.holds("late"))
    }

    @Test("6: a preload that is over, a hold for boot security and a stop throw the kept reads away",
          arguments: ["preloaded", "hold", "stop"])
    func thrownAwayByTheLoop(end: String) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let readOnce = Self.readOnce()
        let start = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot)), readOnce: readOnce)
        await start.loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        #expect(readOnce.holds(Self.modelID))
        switch end {
        case "preloaded":
            await start.loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
            await start.loop.setStartupPreloadLoadOverrideForTesting { id in
                // While the start still loads, its model's read is there.
                #expect(id == Self.modelID && readOnce.holds(id))
            }
            #expect(await start.loop.runStartupPreloadGateForTesting() == .warm)
        case "hold":
            let refusals = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .disabled).servingRefusals
            #expect(!refusals.isEmpty)
            let hold = Task { await start.loop.holdWithoutDarkbloomServing(refusals) }
            #expect(await modelLoadingWaitUntil { await start.loop.bootSecurityHoldActive })
            #expect(!readOnce.holds(Self.modelID), "held")
            hold.cancel()
            await hold.value
        default: _ = await start.loop.shutdownBeforeRegistration()
        }
        #expect(!readOnce.holds(Self.modelID))
    }

    @Test("9: loads that go on behind the preload's time limit still find their reads; the end of the last one ends them")
    func loadsBehindTheTimeLimit() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let readOnce = Self.readOnce()
        _ = readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID)
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0/ignored", hardware: ModelLoadingFixtures.defaultHardware,
                models: [ModelLoadingFixtures.model(Self.modelID)],
                config: ProviderConfig(
                    provider: ProviderSettings(name: "read-once-test", memoryReserveGB: 1),
                    backend: BackendSettings(
                        idleTimeoutMins: 0, maxModelSlots: 1, startupPreloadTimeoutSecs: 1, startupSelftest: false),
                    coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)),
                readOnce: readOnce),
            attestationSigner: nil)
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        await loop.setDaemonStateFileForTesting(sandbox.daemonStateFile)
        await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
        let (release, finish) = AsyncStream<Void>.makeStream()
        await loop.setStartupPreloadLoadOverrideForTesting { _ in for await _ in release {} }
        #expect(await loop.runStartupPreloadGateForTesting() == .timedOut)
        #expect(readOnce.holds(Self.modelID), "the load still running may take it")
        finish.finish()
        #expect(await modelLoadingWaitUntil { !readOnce.holds(Self.modelID) })
    }

    @Test("of two models only the damaged one is refused, and the start goes on with the other, as without the switch",
          arguments: ["test/first", "test/second"], [true, false])
    func onlyTheDamagedModelIsRefused(damaged: String, on: Bool) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let ids = ["test/first", "test/second"]
        var (found, registered, manifests): ([String: URL], [String: String], [ModelManifest]) = ([:], [:], [])
        let readOnce = on ? Self.readOnce() : nil
        for id in ids {
            let snapshot = try Self.snapshot(sandbox, String(id.dropFirst("test/".count)))
            manifests.append(try ModelLoadingFixtures.catalogManifest(modelID: id, snapshot: snapshot))
            if id == damaged { try Self.weights(last: 9).write(to: snapshot.appendingPathComponent("model.safetensors")) }
            found[id] = snapshot
            registered[id] = readOnce == nil
                ? WeightHasher.computeHash(snapshotDir: snapshot) : readOnce?.computeHash(snapshotDir: snapshot, modelID: id)
        }
        let (snapshots, numbers) = (found, registered)
        #expect(numbers.count == 2)
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox,
            models: try ids.map { id in ModelLoadingFixtures.model(id, weightHash: try #require(numbers[id])) },
            modelHashes: numbers)
        await loop.setSpecDecFunnelForTesting(
            SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: ManifestCatalog(manifests: manifests)))
        await loop.setStartupReadOnce(readOnce)
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
        let (tried, loaded) = (StartupReadCounter(), StartupReadCounter())
        await loop.setStartupPreloadLoadOverrideForTesting { id in
            tried.increment()
            let digest = try await loop.readWeightsForLoad(modelId: id, modelPath: try #require(snapshots[id]))
            #expect(id != damaged && digest == numbers[id])
            loaded.increment()
        }
        #expect(await loop.runStartupPreloadGateForTesting() == .warm)
        #expect(tried.value == 2 && loaded.value == 1)
        let refusal = await loop.modelLoadingLastLoadError()?.message ?? "none"
        #expect(refusal.contains(damaged) && refusal.contains("its catalog manifest is another revision's"), "\(refusal)")
        for id in ids {
            #expect(await loop.liveModelHashForTesting(id) == numbers[id])
            #expect(await loop.hasVerifiedWeightFilesForTesting(id) == (id != damaged))
            await loop.dropVerifiedWeights(id)
        }
    }

    // MARK: - Memory

    @Test("8: closing the files leaves them in the file cache for the load")
    func closedButStillCached() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let weights = snapshot.appendingPathComponent("model.safetensors")
        try FileHandle(forWritingTo: weights).synchronize()
        let readOnce = Self.readOnce()
        _ = readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID)
        // Clearing would go on in the background.
        try await Task.sleep(for: .milliseconds(500))
        let closed = try #require(PageCache.residentBytes(fileAt: weights))
        #expect(closed > UInt64(Self.part))
        #expect(readOnce.clearBeforeOwnRead(Self.modelID))
        #expect(PageCache.residentBytes(fileAt: weights) == 0)
    }

    @Test("8: whether the files stay in the cache is asked for all chosen models together")
    func roomIsAskedForAllModels() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshots = [try Self.snapshot(sandbox, "one"), try Self.snapshot(sandbox, "two")]
        let files = StartupReadOnce.files(of: snapshots).map(\.lastPathComponent).sorted()
        #expect(files == ["config.json", "config.json", "model.safetensors", "model.safetensors"])
    }

    // MARK: - The catalog

    @Test("10: with a catalog that can't be reached the load is refused in the words of today")
    func unreachableCatalog() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let manifest = try Self.manifest(snapshot)
        try await Self.expectRefusedAsToday(snapshot, sandbox) { ManifestCatalog(manifest, reachable: false) }
    }

    @Test("17: files of another state than the catalog's are refused in the words of today")
    func anotherState() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let other = try Self.snapshot(sandbox, "other")
        try Self.weights(last: 9).write(to: other.appendingPathComponent("model.safetensors"))
        let manifest = try Self.manifest(other)
        try await Self.expectRefusedAsToday(snapshot, sandbox) { ManifestCatalog(manifest) }
    }

    @Test("12: a model the catalog has no manifest for loads only after a second full read from the disk that agrees")
    func unlistedModelIsReadTwice() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let weights = snapshot.appendingPathComponent("model.safetensors")
        try FileHandle(forWritingTo: weights).synchronize()
        let good = try await Self.start(snapshot, sandbox, catalog: ManifestCatalog(nil), readOnce: Self.readOnce())
        let (own, cached) = (good.own, StartupReadCounter())
        await good.loop.setLoadWeightReaderForTesting { directory, _ in
            own.increment()
            if PageCache.residentBytes(fileAt: weights).map({ $0 >= UInt64(Self.part) }) != false { cached.increment() }
            return VerifiedWeightFiles.read(snapshotDir: directory)
        }
        #expect(try await good.load(snapshot) == good.registered)
        #expect(own.value == 1 && cached.value == 0, "read again, and from the disk")
        await good.loop.dropVerifiedWeights(Self.modelID)

        // One byte came wrong once: the read, and with it the registered number, is of other bytes than the file.
        let wrong = try Self.snapshot(sandbox, "wrong")
        try Self.weights(last: 6).write(to: wrong.appendingPathComponent("model.safetensors"))
        let manifest = try Self.manifest(snapshot)
        for catalog in [ManifestCatalog(nil), ManifestCatalog(manifest)] {
            let bad = try await Self.start(
                snapshot, sandbox, catalog: catalog,
                readOnce: Self.readOnce(.init(read: { _, mode in VerifiedWeightFiles.read(snapshotDir: wrong, mode: mode) })))
            #expect(bad.registered != good.registered)
            await #expect(throws: InferenceError.self) { _ = try await bad.load(snapshot) }
            #expect(await !bad.loop.hasVerifiedWeightFilesForTesting(Self.modelID))
        }
    }

    /// Every way a kept read is thrown away. The load then reads in full
    /// itself, and the catalog can't tell a wrong digest here: only a read
    /// from the disk is a second one.
    @Test("12: whatever the reason, a load's own full read begins once the first read's files left the file cache, or is none",
          arguments: ["touched", "second with tables", "the same, read early", "outside the plan", "after the start"],
          [true, false])
    func ownReadComesFromTheDisk(reason: String, clears: Bool) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let cleared = StartupReadCounter()
        let readOnce = Self.readOnce(.init(
            drop: { _ in
                cleared.increment()
                return clears
            }, pause: {}, hasTables: { _ in true }))
        let start = try await Self.start(snapshot, sandbox, catalog: ManifestCatalog(nil), readOnce: readOnce)
        let (own, clearedBefore) = (start.own, StartupReadCounter())
        await start.loop.setLoadWeightReaderForTesting { directory, _ in
            own.increment()
            for _ in 0 ..< cleared.value { clearedBefore.increment() }
            return VerifiedWeightFiles.read(snapshotDir: directory)
        }
        #expect(cleared.value == 0)
        switch reason {
        case "touched":
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: snapshot.appendingPathComponent("model.safetensors").path)
        case "second with tables": readOnce.keepOnly(["another", Self.modelID])
        case "the same, read early":
            // Beside the first model's own checks, before this load begins.
            readOnce.keepOnly(["another", Self.modelID])
            let reading = StartupWeightReading(environment: [StartupWeightReading.earlyReadKey: "1"])
            await start.loop.setStartupReadingForTesting(reading)
            reading.willLoad("another", next: .init(id: Self.modelID, directory: snapshot), nobodyIsServed: true)
            reading.weightsAreInPlace(read: await start.loop.weightReaderFromDisk)
            await Task.detached { reading.waitUntilRead() }.value
            #expect(own.value == 1)
            reading.willLoad(Self.modelID, next: nil, nobodyIsServed: true)
        case "outside the plan": readOnce.keepOnly(["another"])
        default: readOnce.end()
        }
        if clears {
            #expect(try await start.load(snapshot) == start.registered)
            #expect(own.value == 1 && clearedBefore.value == 2, "both files, before that read")
            #expect(cleared.value == 2, "and never again")
        } else {
            await Self.expectRefusedAsHeld(start, snapshot)
            #expect(own.value == 1)
        }
        await start.loop.dropVerifiedWeights(Self.modelID)
    }

    /// With files another program really holds in memory: macOS still reports
    /// that it took them out of the file cache.
    @Test("12: while a program holds the weights in memory a load needs the catalog's manifest; without one it waits for them",
          arguments: [true, false])
    func heldInMemory(listed: Bool) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let weights = snapshot.appendingPathComponent("model.safetensors")
        let readOnce = Self.readOnce(.init(pause: {}))
        let start = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(listed ? try Self.manifest(snapshot) : nil), readOnce: readOnce)
        let held = try HeldFile(weights)
        defer { held.release() }
        #expect(PageCache.drop(fileAt: weights), "what macOS says")
        // So that the load reads in full itself.
        readOnce.end()
        if listed {
            #expect(try await start.load(snapshot) == start.registered)
            #expect(start.own.value == 1)
        } else {
            for reads in 1 ... 2 {
                await Self.expectRefusedAsHeld(start, snapshot)
                #expect(start.own.value == reads)
            }
            held.release()
            #expect(try await start.load(snapshot) == start.registered)
            #expect(start.own.value == 3)
        }
        await start.loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("12: an early read that came from memory stays one when the files are free again before the load takes it")
    func earlyReadFromMemory() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let readOnce = Self.readOnce(.init(pause: {}))
        let start = try await Self.start(snapshot, sandbox, catalog: ManifestCatalog(nil), readOnce: readOnce)
        let held = try HeldFile(snapshot.appendingPathComponent("model.safetensors"))
        defer { held.release() }
        readOnce.end()
        let reading = StartupWeightReading(environment: [StartupWeightReading.earlyReadKey: "1"])
        await start.loop.setStartupReadingForTesting(reading)
        reading.willLoad("another", next: .init(id: Self.modelID, directory: snapshot), nobodyIsServed: true)
        reading.weightsAreInPlace(read: await start.loop.weightReaderFromDisk)
        await Task.detached { reading.waitUntilRead() }.value
        held.release()
        #expect(readOnce.clearBeforeOwnRead(Self.modelID))
        reading.willLoad(Self.modelID, next: nil, nobodyIsServed: true)
        await Self.expectRefusedAsHeld(start, snapshot)
        #expect(start.own.value == 1, "the early one")
        #expect(try await start.load(snapshot) == start.registered)
        #expect(start.own.value == 2)
        await start.loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("12: the files of a read that breaks off are cleared before the model is hashed as today")
    func aReadThatBreaksOffIsCleared() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let cleared = StartupReadCounter()
        let readOnce = Self.readOnce(.init(read: { _, _ in nil }, drop: { _ in
            cleared.increment()
            return true
        }))
        #expect(readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID) == WeightHasher.computeHash(snapshotDir: snapshot))
        #expect(cleared.value == 2, "both files")
        #expect(!readOnce.holds(Self.modelID))
    }

    @Test("12: a file a program is only reading is tried again for a while")
    func triesForAWhile() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let (tries, pauses) = (StartupReadCounter(), StartupReadCounter())
        let readOnce = Self.readOnce(.init(drop: { file in
            guard file.lastPathComponent == "model.safetensors" else { return true }
            tries.increment()
            return tries.value > 3
        }, pause: { pauses.increment() }))
        _ = readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID)
        #expect(readOnce.clearBeforeOwnRead(Self.modelID))
        #expect(tries.value == 4 && pauses.value == 3)
    }

    @Test("12: large files, whose every look takes a while, don't keep a load waiting for longer than about a second")
    func givesUpAfterASecond() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let looks = StartupReadCounter()
        let readOnce = Self.readOnce(.init(drop: { _ in
            looks.increment()
            usleep(200_000)
            return false
        }, pause: {}))
        _ = readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID)
        #expect(!readOnce.clearBeforeOwnRead(Self.modelID))
        // Two files: 6 looks in time, 20 without the limit.
        #expect(looks.value >= 4 && looks.value <= 8, "\(looks.value)")
    }

    @Test("12: without a manifest files that can't be cleared refuse every load until they can, and the message says why")
    func refusedUntilCleared() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let other = try Self.snapshot(sandbox, "other")
        let works = StartupReadCounter()
        let readOnce = Self.readOnce(
            .init(drop: { file in works.value > 0 || file.path.hasPrefix(other.path) }, pause: {}))
        _ = readOnce.computeHash(snapshotDir: other, modelID: "test/other")
        let start = try await Self.start(snapshot, sandbox, catalog: ManifestCatalog(nil), readOnce: readOnce)
        for reads in 1 ... 2 {
            await Self.expectRefusedAsHeld(start, snapshot)
            #expect(start.own.value == reads)
        }
        #expect(readOnce.clearBeforeOwnRead("test/other"), "another model isn't touched by it")
        works.increment()
        #expect(try await start.load(snapshot) == start.registered)
        #expect(start.own.value == 3)
        await start.loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("12: a file that is gone counts as cleared")
    func aGoneFileIsCleared() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let readOnce = Self.readOnce(.init(pause: {}))
        _ = readOnce.computeHash(snapshotDir: snapshot, modelID: Self.modelID)
        try FileManager.default.removeItem(at: snapshot.appendingPathComponent("config.json"))
        #expect(readOnce.clearBeforeOwnRead(Self.modelID))
    }

    @Test("a start where files don't leave the file cache reads as without the switch")
    func offWhereNothingIsCleared() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshots = [try Self.snapshot(sandbox, "one"), try Self.snapshot(sandbox, "two")]
        // An empty file is never in memory, so it would show nothing.
        for snapshot in snapshots { try Data().write(to: snapshot.appendingPathComponent("tokenizer.json")) }
        #expect(StartupReadOnce.files(of: snapshots).count == 6)
        let (tried, others) = (StartupReadCounter(), StartupReadCounter())
        let clears = StartupReadOnce.forStart(directories: snapshots, hooks: .init(drop: { file in
            (file.lastPathComponent == "config.json" ? tried : others).increment()
            return true
        }))
        #expect(clears != nil && tried.value == 2 && others.value == 0, "the smallest file of each snapshot")
        #expect(StartupReadOnce.forStart(directories: snapshots, hooks: .init(drop: { _ in false }, pause: {})) == nil)
        let on = [StartupReadOnce.environmentKey: "1"]
        #expect(StartupReadOnce.forStart(directories: snapshots, environment: on) != nil)
        #expect(StartupReadOnce.forStart(directories: snapshots, environment: [:]) == nil)
    }

    @Test("8: the digests of a model with tables are kept only for the first load")
    func tablesOnlyForTheFirstLoad() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        for (plan, holds) in [(["a", "b"], true), (["b", "a"], false)] {
            let readOnce = Self.readOnce(.init(hasTables: { _ in true }))
            _ = readOnce.computeHash(snapshotDir: snapshot, modelID: "a")
            readOnce.keepOnly(plan)
            #expect(readOnce.holds("a") == holds)
        }
    }

    // MARK: - Off

    @Test("13: off unless exactly 1, and then a load reads in full itself")
    func off() async throws {
        #expect(StartupReadOnce.isOn(environment: [StartupReadOnce.environmentKey: "1"]))
        for value in [nil, "", "0", "true", " 1"] {
            #expect(!StartupReadOnce.isOn(environment: value.map { [StartupReadOnce.environmentKey: $0] } ?? [:]))
        }
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let start = try await Self.start(
            snapshot, sandbox, catalog: ManifestCatalog(try Self.manifest(snapshot)), readOnce: nil)
        #expect(try await start.load(snapshot) == start.registered)
        #expect(start.own.value == 1)
        await start.loop.dropVerifiedWeights(Self.modelID)
    }

    /// Weights that are a link into a blob store, as the Hugging Face cache lays them out.
    private static func linkedSnapshot(_ sandbox: ModelLoadingSandbox) throws -> (snapshot: URL, blobs: URL) {
        let snapshot = try sandbox.makeSnapshot("linked")
        let blobs = sandbox.root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let (blob, weights) = (blobs.appendingPathComponent("blob"), snapshot.appendingPathComponent("model.safetensors"))
        try Self.weights().write(to: blob)
        try FileManager.default.removeItem(at: weights)
        try FileManager.default.createSymbolicLink(at: weights, withDestinationURL: blob)
        return (snapshot, blobs)
    }
}

extension TinyModelLoadTests {
    /// The same through the real loader, with a tiny model.
    @Suite("One full read for the registration and the load")
    struct StartupReadOnceCases {
        /// `edit` runs once between the kept read and the container load.
        private func withStart(
            seed: UInt64, edit: @escaping @Sendable (_ snapshot: URL) throws -> Void,
            _ body: (_ loop: ProviderLoop, _ checkpoint: TinyModelCheckpoint, _ registered: String,
                     _ own: StartupReadCounter) async throws -> Void
        ) async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: seed)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            try await checkpoint.withModelCache {
                let snapshot = try checkpoint.resolvedSnapshot()
                let readOnce = StartupReadOnce(mode: .fast)
                let registered = try #require(readOnce.computeHash(snapshotDir: snapshot, modelID: checkpoint.modelID))
                var info = try checkpoint.scannedModelInfo()
                info.weightHash = registered
                let edits = StartupReadCounter()
                let loop = try await ModelLoadingFixtures.makeLoop(
                    sandbox: sandbox, models: [info], modelHashes: [checkpoint.modelID: registered],
                    beforeModelLoad: { _ in
                        guard edits.value == 0 else { return }
                        edits.increment()
                        do { try edit(snapshot) } catch { Issue.record(error) }
                    })
                try await ModelLoadingFixtures.publishCatalogManifests([checkpoint.modelID: snapshot], on: loop)
                await loop.setStartupReadOnce(readOnce)
                let own = StartupReadCounter()
                await loop.setLoadWeightReaderForTesting { directory, _ in
                    own.increment()
                    return VerifiedWeightFiles.read(snapshotDir: directory)
                }
                try await body(loop, checkpoint, registered, own)
            }
        }

        private static func flipByte(at position: String, of file: URL) throws {
            var bytes = try Data(contentsOf: file)
            let index = switch position {
            case "beginning": 9
            case "middle": bytes.count / 2
            default: bytes.count - 1
            }
            bytes[index] ^= 0x01
            try ModelLoadingFixtures.rewriteKeepingSizeAndTime(file, with: bytes)
        }

        @Test("a load serves from the kept read; 18: a file that was only touched meanwhile changes nothing",
              arguments: [false, true])
        func loadsFromTheKeptRead(touched: Bool) async throws {
            try await withStart(seed: 31, edit: { snapshot in
                guard touched else { return }
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: snapshot.appendingPathComponent("model.safetensors").path)
            }) { loop, checkpoint, registered, own in
                try await loop.ensureModelLoaded(modelId: checkpoint.modelID)
                #expect(own.value == 0)
                #expect(await loop.challengeModelHashes().perModel == [checkpoint.modelID: registered])
                #expect(await loop.liveModelHashForTesting(checkpoint.modelID) == registered)
                #expect(await loop.unloadModel(checkpoint.modelID))
                // The next load of the same process reads in full, as today.
                try await loop.ensureModelLoaded(modelId: checkpoint.modelID)
                #expect(own.value == 1)
                #expect(await loop.unloadModel(checkpoint.modelID))
            }
        }

        @Test("2, 19: a byte changed after the kept read refuses the load, and every further one, catalog reachable or not",
              arguments: ["beginning", "middle", "end"], [true, false])
        func changedBytesStayRefused(position: String, reachable: Bool) async throws {
            try await withStart(seed: 37, edit: { snapshot in
                try Self.flipByte(at: position, of: snapshot.appendingPathComponent("model.safetensors"))
            }) { loop, checkpoint, registered, own in
                let modelID = checkpoint.modelID
                await #expect(throws: (any Error).self) { try await loop.ensureModelLoaded(modelId: modelID) }
                #expect(own.value == 0)
                // Refused by the check of each chunk, before the files are compared once more.
                let refusal = await loop.modelLoadingLastLoadError()
                #expect(refusal?.message.contains("no longer match the bytes verified") == true, "\(refusal?.message ?? "none")")
                if !reachable {
                    await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(
                        resolver: SpecDecResolver(), catalog: ManifestCatalog(nil, reachable: false)))
                }
                await #expect(throws: (any Error).self) { try await loop.ensureModelLoaded(modelId: modelID) }
                #expect(own.value == 1, "the second try reads in full")
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                #expect(await !loop.hasVerifiedWeightFilesForTesting(modelID))
                #expect(await loop.challengeModelHashes().perModel.isEmpty)
                #expect(await loop.liveModelHashForTesting(modelID) == registered, "the number stays as today")
            }
        }

        @Test("a file added while the model loads refuses it, though the load never reads that file")
        func aFileAddedMeanwhileRefuses() async throws {
            try await withStart(seed: 41, edit: { snapshot in
                try Data("more".utf8).write(to: snapshot.appendingPathComponent("more.safetensors"))
            }) { loop, checkpoint, registered, own in
                await #expect(throws: (any Error).self) { try await loop.ensureModelLoaded(modelId: checkpoint.modelID) }
                #expect(own.value == 0)
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                #expect(await loop.modelLoadingLastLoadError()?.message.contains("changed while it was loading") == true)
                #expect(await loop.liveModelHashForTesting(checkpoint.modelID) == registered)
            }
        }

        @Test("7: a model with a kept read isn't read early beside the load before it")
        func noEarlyReadOfAKeptModel() async throws {
            try await withStart(seed: 43, edit: { _ in }) { loop, checkpoint, _, _ in
                let directory = try checkpoint.resolvedSnapshot()
                let kept = await loop.startupEarlyRead(of: checkpoint.modelID)
                #expect(kept == nil)
                await loop.setStartupReadOnce(nil)
                let without = await loop.startupEarlyRead(of: checkpoint.modelID)
                #expect(without == StartupWeightReading.Model(id: checkpoint.modelID, directory: directory))
            }
        }
    }
}

/// A file as another program holds it locked in memory.
private final class HeldFile {
    private var held: (bytes: UnsafeMutableRawPointer, count: Int)?

    init(_ file: URL) throws {
        let count = try Data(contentsOf: file).count
        let descriptor = open(file.path, O_RDONLY)
        defer { close(descriptor) }
        let bytes = try #require(mmap(nil, count, PROT_READ, MAP_SHARED, descriptor, 0))
        try #require(bytes != MAP_FAILED)
        held = (bytes, count)
        try #require(mlock(bytes, count) == 0)
    }

    func release() {
        guard let (bytes, count) = held else { return }
        held = nil
        munlock(bytes, count)
        munmap(bytes, count)
    }
}

private final class StartupReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

extension ProviderLoop {
    fileprivate func setStartupReadOnce(_ readOnce: StartupReadOnce?) { startupReadOnce = readOnce }
}
