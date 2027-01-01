import Foundation
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// The read made for the registration keeps the weights of the model a start
/// loads first (`StartupReadOnce.keepWeights`): for which model and on which
/// Mac, that no load can take them before it has accepted their digest, that
/// every other way frees them, and that no gate counts them against the load
/// they were kept for. Loads of real weights are in `TinyModelLoadTests` below.
@Suite("The registration's read keeps the first model's weights")
struct KeptRegistrationWeightsTests {
    private static let modelID = "test/kept-weights"
    fileprivate static let all: HeldWeightNames.Filter = { _, _ in true }

    /// A snapshot with a real weight file: only such a one can be kept.
    private static func snapshot(_ sandbox: ModelLoadingSandbox, _ name: String = "kept") throws -> URL {
        let directory = try sandbox.makeSnapshot(name)
        let header = Data(#"{"w":{"dtype":"U8","shape":[40000],"data_offsets":[0,40000]}}"#.utf8)
        var length = UInt64(header.count).littleEndian
        let file = withUnsafeBytes(of: &length) { Data($0) } + header + Data(repeating: 5, count: 40_000)
        let weights = directory.appendingPathComponent("model.safetensors")
        try file.write(to: weights)
        // Only what is on the disk can leave the file cache for a second read.
        try FileHandle(forWritingTo: weights).synchronize()
        return directory
    }

    // MARK: - Whose weights

    @Test("they are kept for the named model alone, on a Mac with more than 128 GB that keeps the files cached; its number stays")
    func whoseWeights() throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let number = try #require(WeightHasher.computeHash(snapshotDir: snapshot))
        let cases: [(what: String, named: String?, memoryGB: UInt64, mode: VerifiedReadMode, isKnown: Bool, keeps: Bool)] = [
            ("the named model", Self.modelID, 256, .fast, true, true),
            ("nobody is named", nil, 256, .fast, true, false),
            ("another model is", "test/other", 256, .fast, true, false),
            ("128 GB of memory", Self.modelID, 128, .fast, true, false),
            ("files that aren't cached", Self.modelID, 256, .plain, true, false),
            ("a load nobody knows beforehand", Self.modelID, 256, .fast, false, false),
        ]
        for one in cases {
            let reads = KeptReads()
            let once = reads.readOnce(memoryGB: one.memoryGB, mode: one.mode, taken: one.isKnown ? Self.all : nil)
            if let named = one.named { once.keepWeights(of: named) }
            #expect(once.computeHash(snapshotDir: snapshot, modelID: Self.modelID) == number, "\(one.what)")
            #expect(once.holds(Self.modelID), "\(one.what)")
            #expect(once.keepsWeights(of: Self.modelID) == one.keeps, "\(one.what)")
            #expect(reads.all.count == 1 && reads.all.allSatisfy { !$0.opensWeights }, "\(one.what)")
            once.end()
        }
    }

    // MARK: - Who may take them

    enum Load: String, CaseIterable, Sendable { case accepted, somebodyIsServed, unlisted, otherDigest }

    @Test("only a load that has accepted the digest and has the catalog's manifest may take them, while nobody is served",
          arguments: Load.allCases)
    func whoMayTakeThem(load: Load) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let reads = KeptReads()
        let once = reads.readOnce()
        once.keepWeights(of: Self.modelID)
        let number = try #require(once.computeHash(snapshotDir: snapshot, modelID: Self.modelID))
        let accepted = load == .otherDigest ? String(repeating: "0", count: 64) : number
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(Self.modelID, weightHash: accepted)],
            modelHashes: [Self.modelID: accepted])
        let files = try #require(reads.all.first)
        #expect(files.keepsWeights && !files.opensWeights, "shut until a load accepts them")
        let manifest = try ModelLoadingFixtures.catalogManifest(modelID: Self.modelID, snapshot: snapshot)
        let catalog = WatchingCatalog(manifest: load == .unlisted ? nil : manifest, files: files)
        await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: catalog))
        await loop.keep(once, reading: KeptReads.reading(of: Self.modelID, nobodyIsServed: load != .somebodyIsServed))
        let own = KeptReads()
        await loop.setLoadWeightReaderForTesting { directory, _ in
            own.add(VerifiedWeightFiles.read(snapshotDir: directory))
        }

        if load == .otherDigest {
            await #expect(throws: InferenceError.self) {
                _ = try await loop.readWeightsForLoad(modelId: Self.modelID, modelPath: snapshot)
            }
            #expect(!files.opensWeights)
        } else {
            #expect(try await loop.readWeightsForLoad(modelId: Self.modelID, modelPath: snapshot) == number)
            #expect(files.opensWeights == (load == .accepted) && files.keepsWeights == (load == .accepted))
        }
        // Once more behind the load's own read where there is no manifest.
        let asked = switch load {
        case .otherDigest: 0
        case .unlisted: 2
        case .accepted, .somebodyIsServed: 1
        }
        #expect(await catalog.wereOpen == Array(repeating: false, count: asked), "shut while the catalog is asked")
        // Without a manifest two full reads have to agree, as without the weights.
        #expect(own.all.count == (load == .unlisted ? 1 : 0))
        await loop.dropVerifiedWeights(Self.modelID)
        files.dropHeldWeights()
    }

    // MARK: - Every other way frees them

    enum Way: String, CaseIterable, Sendable { case end, endBeforeTheReadIsThrough, outsideThePlan, changedFile, noRoom }

    @Test("a read nobody goes on with frees them at once", arguments: Way.allCases)
    func everyOtherWayFreesThem(way: Way) throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let reads = KeptReads()
        let once = reads.readOnce()
        once.keepWeights(of: Self.modelID)
        if way == .endBeforeTheReadIsThrough { once.end() }
        #expect(once.computeHash(snapshotDir: snapshot, modelID: Self.modelID) != nil)
        let files = try #require(reads.all.first)
        #expect(files.keepsWeights == (way != .endBeforeTheReadIsThrough))
        switch way {
        case .end: once.end()
        case .endBeforeTheReadIsThrough: break
        case .outsideThePlan: once.keepOnly(["test/other"])
        case .changedFile:
            try Data("other bytes".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
            let taken = once.take(Self.modelID, directory: snapshot)
            #expect(taken?.files.digest == nil)
        case .noRoom:
            #expect(once.dropKeptWeights(.noRoom))
            #expect(once.holds(Self.modelID), "the digests stay, so the load reads its files once and not twice")
            #expect(!once.dropKeptWeights(.noRoom))
        }
        #expect(!files.keepsWeights && !files.opensWeights)
        once.end()
    }

    // MARK: - Room

    @Test("where the load and its draft model don't fit beside them they go before the first gate looks",
          arguments: [(1.0, 0, false, true), (-1.0, 0, false, false), (1.0, 2, false, false), (3.0, 2, false, true),
                      (1.0, 2, true, true)] as [(Double, UInt64, Bool, Bool)])
    func theyMakeRoom(spareGb: Double, assistantGB: UInt64, isInline: Bool, stay: Bool) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let snapshot = try Self.snapshot(sandbox)
        let reads = KeptReads()
        let once = reads.readOnce()
        once.keepWeights(of: Self.modelID)
        let number = try #require(once.computeHash(snapshotDir: snapshot, modelID: Self.modelID))
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(Self.modelID, weightHash: number)],
            modelHashes: [Self.modelID: number])
        await loop.keep(once, reading: KeptReads.reading(of: Self.modelID))
        let required = ModelLoadAdmission.requiredToLoadGb(weightsGb: 10, headroomGb: await loop.loadHeadroomGb)
        await ModelLoadingFixtures.setAvailableMemory(loop, gb: required + spareGb)
        let assistant = SpecDecArtifact(
            directory: snapshot, source: isInline ? .inline : .local, revision: "r",
            artifactBytes: assistantGB << 30, residentBytes: assistantGB << 30, manifestSHA256: nil)
        let preparation = SpecDecPreparation(
            artifact: assistantGB == 0 ? nil : assistant,
            status: assistantGB == 0 ? .disabled(.configDisabled, configured: false) : .candidate(assistant))
        await loop.dropKeptWeightsWithoutRoom(for: "test/other", targetWeightsGb: 1_000, preparation: preparation)
        #expect(once.keepsWeights(of: Self.modelID), "another model's load leaves them alone")
        await loop.dropKeptWeightsWithoutRoom(for: Self.modelID, targetWeightsGb: 10, preparation: preparation)
        #expect(once.keepsWeights(of: Self.modelID) == stay)
        #expect(once.holds(Self.modelID))
        once.end()
    }

    // MARK: - Whole starts

    enum Kind: String, CaseIterable, Sendable {
        case oneModel, modelByModel, allReadBeforeTheFirstLoad, switchOff, noPreload, memoryFull
        /// Before the load of the first model gets to its read.
        case firstLoadRefused
    }

    @Test("a start keeps them for the model it loads right behind its read and for no other; a full memory skips no model for them",
          arguments: Kind.allCases)
    func inAStart(kind: Kind) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let ids = [.oneModel, .noPreload].contains(kind) ? ["test/one"] : ["test/one", "test/two"]
        var (found, manifests): ([String: URL], [ModelManifest]) = ([:], [])
        for id in ids {
            let snapshot = try Self.snapshot(sandbox, String(id.dropFirst("test/".count)))
            manifests.append(try ModelLoadingFixtures.catalogManifest(modelID: id, snapshot: snapshot))
            found[id] = snapshot
        }
        let (snapshots, reads, kept, loaded) = (found, KeptReads(), KeptReads.Names(), KeptReads.Names())
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0/ignored", hardware: ModelLoadingFixtures.defaultHardware,
                models: ids.map { ModelLoadingFixtures.model($0) },
                config: ProviderConfig(
                    provider: ProviderSettings(name: "kept-weights-test", memoryReserveGB: 1),
                    backend: BackendSettings(startupPreload: kind != .noPreload, startupSelftest: false)),
                registrationRead: RegistrationRead(
                    loadsModelByModel: kind != .allReadBeforeTheFirstLoad, makeReadOnce: { reads.readOnce() },
                    read: { model, readOnce in
                        let hash = snapshots[model.id].flatMap { readOnce?.computeHash(snapshotDir: $0, modelID: model.id) }
                        if readOnce?.keepsWeights(of: model.id) == true { kept.add(model.id) }
                        return .init(hashes: hash.map { [model.id: $0] } ?? [:])
                    })),
            attestationSigner: nil)
        await loop.setSpecDecFunnelForTesting(
            SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: ManifestCatalog(manifests: manifests)))
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        await loop.setDaemonStateFileForTesting(sandbox.daemonStateFile)
        await loop.setStartupReadingForTesting(StartupWeightReading(
            environment: kind == .switchOff ? [:] : [StartupWeightReading.weightsInPlaceKey: "1"], setManyReaders: { _ in }))
        await loop.setStartupPreloadFreeMemoryOverrideForTesting {
            kind == .memoryFull && reads.all.contains(where: \.keepsWeights) ? 0 : 1_000
        }
        await loop.setStartupPreloadLoadOverrideForTesting { id in
            if id == "test/one" { await loop.startupModelReads?.goOn() }
            guard let snapshot = snapshots[id], kind != .firstLoadRefused || id != "test/one" else {
                throw InferenceError.noModelLoaded
            }
            #expect(id == "test/one" || reads.all.allSatisfy { !$0.keepsWeights || $0.opensWeights }, "room for the next model")
            _ = try await loop.readWeightsForLoad(modelId: id, modelPath: snapshot)
            loaded.add(reads.of(snapshot).contains(where: \.opensWeights) ? "\(id) with its weights" : id)
        }

        #expect(await loop.readForRegistration())
        #expect(await loop.runStartupPreloadGateForTesting() == (kind == .noPreload ? .disabled : .warm))
        let keeps = [.oneModel, .modelByModel].contains(kind)
        #expect(kept.all == (keeps || [.memoryFull, .firstLoadRefused].contains(kind) ? ["test/one"] : []), "\(kept.all)")
        let first = keeps ? "test/one with its weights" : "test/one"
        let expected = switch kind {
        case .noPreload: [String]()
        case .firstLoadRefused: ["test/two"]
        default: [first] + ids.dropFirst()
        }
        #expect(loaded.all == expected, "\(loaded.all)")
        #expect(reads.all.count == ids.count, "one read each")
        for id in ids { await loop.dropVerifiedWeights(id) }
        #expect(reads.all.filter(\.keepsWeights).count == (keeps ? 1 : 0), "only what its load would have taken")
        for files in reads.all { files.dropHeldWeights() }
    }
}

extension TinyModelLoadTests {
    /// The same through the real loader, with a tiny model.
    @Suite("The registration's read keeps the first model's weights")
    struct KeptRegistrationWeightsCases {
        private func withStart(
            seed: UInt64, memory: @escaping @Sendable (_ isKept: Bool) -> UInt64 = { _ in 64 << 30 },
            edit: @escaping @Sendable (_ weights: URL) throws -> Void = { _ in },
            _ body: (_ loop: ProviderLoop, _ checkpoint: TinyModelCheckpoint, _ registered: String, _ reads: KeptReads) async throws -> Void
        ) async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: seed)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            try await checkpoint.withModelCache {
                let snapshot = try checkpoint.resolvedSnapshot()
                let reads = KeptReads()
                let once = reads.readOnce()
                once.keepWeights(of: checkpoint.modelID)
                let registered = try #require(once.computeHash(snapshotDir: snapshot, modelID: checkpoint.modelID))
                var info = try checkpoint.scannedModelInfo()
                info.weightHash = registered
                let budget = GlobalKVCacheBudget(
                    activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs: [checkpoint.modelID]),
                    configReserveBytes: 0,
                    memorySnapshot: {
                        .init(total: 64 << 30, active: 0, cache: 0,
                              systemAvailable: memory(reads.all.contains(where: \.keepsWeights)))
                    })
                let loop = try ProviderLoop(
                    config: ProviderLoopConfig(
                        coordinatorURL: "ws://127.0.0.1:0/ignored", hardware: ModelLoadingFixtures.defaultHardware,
                        models: [info],
                        config: ProviderConfig(
                            provider: ProviderSettings(name: "kept-weights-test", memoryReserveGB: 0),
                            backend: BackendSettings(idleTimeoutMins: 0, mtpMode: .off)),
                        modelHashes: [checkpoint.modelID: registered]),
                    attestationSigner: nil,
                    beforeModelLoad: { _ in
                        do { try edit(snapshot.appendingPathComponent("model.safetensors")) } catch { Issue.record(error) }
                    },
                    kvBudgetForTesting: budget)
                await loop.setDaemonStateFileForTesting(sandbox.daemonStateFile)
                await loop.setEngineV2RuntimeForTesting(EngineV2Runtime())
                try await ModelLoadingFixtures.publishCatalogManifests([checkpoint.modelID: snapshot], on: loop)
                await loop.keep(once, reading: KeptReads.reading(of: checkpoint.modelID))
                await loop.setLoadWeightReaderForTesting { directory, _ in
                    reads.add(VerifiedWeightFiles.read(snapshotDir: directory))
                }
                try await body(loop, checkpoint, registered, reads)
            }
        }

        @Test("the load takes them over, reads nothing itself and serves the registered number")
        func theLoadTakesThem() async throws {
            try await withStart(seed: 61) { loop, checkpoint, registered, reads in
                let before = HeldWeightTensors.handOvers.loads
                try await loop.ensureModelLoaded(modelId: checkpoint.modelID)
                #expect(HeldWeightTensors.handOvers.loads == before + 1)
                #expect(reads.all.count == 1 && !reads.all[0].keepsWeights)
                #expect(await loop.challengeModelHashes().perModel == [checkpoint.modelID: registered])
                #expect(await loop.unloadModel(checkpoint.modelID))
            }
        }

        @Test("a byte changed behind the read refuses the load in the words of today, and nothing of it is taken")
        func aChangedByteIsRefused() async throws {
            try await withStart(seed: 67, edit: { file in
                var bytes = try Data(contentsOf: file)
                bytes[bytes.count - 1] ^= 0x01
                try ModelLoadingFixtures.rewriteKeepingSizeAndTime(file, with: bytes)
            }) { loop, checkpoint, registered, reads in
                let before = HeldWeightTensors.handOvers.loads
                await #expect(throws: (any Error).self) { try await loop.ensureModelLoaded(modelId: checkpoint.modelID) }
                let refusal = await loop.modelLoadingLastLoadError()?.message ?? "none"
                #expect(refusal.contains("no longer match the bytes verified"), "\(refusal)")
                #expect(HeldWeightTensors.handOvers.loads == before && reads.all.count == 1)
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                #expect(await loop.liveModelHashForTesting(checkpoint.modelID) == registered)
            }
        }

        @Test("a memory they fill refuses no load: they go, and the model loads from its files with the same number")
        func aFullMemoryRefusesNothing() async throws {
            try await withStart(seed: 71, memory: { $0 ? 1 << 20 : 64 << 30 }) { loop, checkpoint, registered, reads in
                let before = HeldWeightTensors.handOvers.loads
                try await loop.ensureModelLoaded(modelId: checkpoint.modelID)
                #expect(HeldWeightTensors.handOvers.loads == before && reads.all.count == 1)
                #expect(await loop.challengeModelHashes().perModel == [checkpoint.modelID: registered])
                #expect(await loop.unloadModel(checkpoint.modelID))
            }
        }

        /// The first gates see enough here, and only the last one doesn't. The
        /// engine that would follow is refused by the fixture.
        @Test("nor does the last gate alone")
        func theLastGateRefusesNothing() async throws {
            try await withStart(seed: 73, memory: { $0 ? 1 << 20 : 64 << 30 }) { loop, checkpoint, _, reads in
                await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1_000)
                do {
                    try await loop.ensureModelLoaded(modelId: checkpoint.modelID)
                    Issue.record("the fixture builds no engine")
                } catch {
                    #expect(!"\(error)".contains("Insufficient memory"), "\(error)")
                }
                #expect(reads.all.allSatisfy { !$0.keepsWeights })
            }
        }
    }
}

/// A catalog that looks whether the kept weights are open while it is asked.
private actor WatchingCatalog: SpecDecCatalogLooking {
    private let manifest: ModelManifest?
    private let files: VerifiedWeightFiles
    private(set) var wereOpen: [Bool] = []

    init(manifest: ModelManifest?, files: VerifiedWeightFiles) {
        self.manifest = manifest
        self.files = files
    }

    func model(id: String) async throws -> CatalogModel? { nil }

    func manifest(id: String, aggregateSHA256: String) async throws -> ModelManifest? {
        wereOpen.append(files.opensWeights)
        return manifest
    }
}

/// The reads of a start, to look at what each one kept.
private final class KeptReads: @unchecked Sendable {
    final class Names: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var all: [String] { lock.withLock { stored } }
        func add(_ name: String) { lock.withLock { stored.append(name) } }
    }

    private let lock = NSLock()
    private var stored: [(directory: URL?, files: VerifiedWeightFiles)] = []
    var all: [VerifiedWeightFiles] { lock.withLock { stored.map(\.files) } }
    func of(_ directory: URL) -> [VerifiedWeightFiles] {
        lock.withLock { stored.filter { $0.directory == directory }.map(\.files) }
    }

    @discardableResult
    func add(_ files: VerifiedWeightFiles?, of directory: URL? = nil) -> VerifiedWeightFiles? {
        if let files { lock.withLock { stored.append((directory, files)) } }
        return files
    }

    func readOnce(
        memoryGB: UInt64 = 256, mode: VerifiedReadMode = .fast, taken: HeldWeightNames.Filter? = KeptRegistrationWeightsTests.all
    ) -> StartupReadOnce {
        var hooks = StartupReadOnce.Hooks()
        hooks.read = { self.add(VerifiedWeightFiles.read(snapshotDir: $0, mode: $1), of: $0) }
        hooks.weightsTaken = { _, _ in taken }
        hooks.physicalMemory = memoryGB << 30
        return StartupReadOnce(mode: mode, hooks: hooks)
    }

    /// A start at the load of `modelID`, its first one.
    static func reading(of modelID: String, nobodyIsServed: Bool = true) -> StartupWeightReading {
        let reading = StartupWeightReading(
            environment: [StartupWeightReading.weightsInPlaceKey: "1"], setManyReaders: { _ in })
        reading.willLoad(modelID, next: nil, nobodyIsServed: nobodyIsServed)
        return reading
    }
}

extension ProviderLoop {
    fileprivate func keep(_ readOnce: StartupReadOnce, reading: StartupWeightReading) {
        startupReadOnce = readOnce
        startupReading = reading
    }
}
