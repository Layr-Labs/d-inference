import Foundation
import MLX
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

// A local load checks its weights against one full read of the model's files
// (`VerifiedLocalLoad`). A file changed before the load, during it or after
// its bytes were checked is refused or does not reach the model.

/// Files of a model folder without a model: what the check itself proves.
@Suite struct VerifiedLocalLoadTests {
    private struct Folder {
        let url: URL
        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("verified-local-load-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try write("{}", to: "config.json")
            try write("tokens", to: "tokenizer.json")
            try Data(repeating: 7, count: 3 << 20).write(to: self["model-00001-of-00002.safetensors"])
            try Data(repeating: 9, count: 1 << 10).write(to: self["model-00002-of-00002.safetensors"])
        }
        subscript(name: String) -> URL { url.appendingPathComponent(name) }
        func write(_ text: String, to name: String) throws { try Data(text.utf8).write(to: self[name]) }
        /// Changes one byte in place: same file, size and name.
        func flip(_ name: String, at offset: UInt64 = 5) throws {
            let handle = try FileHandle(forUpdating: self[name])
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            let byte = try #require(try handle.read(upToCount: 1)).first!
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data([byte ^ 0xff]))
        }
        func remove() { try? FileManager.default.removeItem(at: url) }
        var weights: [URL] {
            ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"].map { self[$0] }
        }
    }

    private func read(_ url: URL, _ range: Range<Int>) throws -> Data {
        let source = try #require(try WeightFileSources.source(for: url))
        var data = Data(count: range.count)
        try data.withUnsafeMutableBytes { try source.read(into: $0, at: range.lowerBound) }
        return data
    }

    @Test func anUnchangedFolderKeepsItsHashWhicheverFilesTheLoadChecked() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let whole = try #require(WeightHasher.computeHash(snapshotDir: folder.url))
        for checked in [[], Array(folder.weights.prefix(1)), folder.weights] {
            let load = try #require(await VerifiedLocalLoad.read(directory: folder.url))
            #expect(load.digest == whole)
            load.didLoad(checked)
            #expect(await load.hashAfterLoad(modelID: "m") == whole)
        }
    }

    /// Before and during the load: the chunk that changed is refused in the
    /// buffer it was read into, whenever the change came.
    @Test func aChunkThatChangedIsRefusedBeforeItsBytesAreUsed() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url))
        let shard = folder.weights[0]
        #expect(try read(shard, 0..<1 << 20) == Data(repeating: 7, count: 1 << 20))
        try folder.flip(shard.lastPathComponent, at: 2 << 20)
        #expect(try read(shard, 1 << 20..<2 << 20) == Data(repeating: 7, count: 1 << 20))
        #expect(throws: (any Error).self) { try read(shard, 2 << 20..<3 << 20) }
        #expect(throws: (any Error).self) { try read(shard, (2 << 20) + 100..<(2 << 20) + 200) }
        _ = load
    }

    /// Only a file the load reports as checked is exempt from the second read.
    @Test func everyOtherFileIsReadAgainAfterTheLoad() async throws {
        for changed in ["config.json", "tokenizer.json", "model-00002-of-00002.safetensors"] {
            let folder = try Folder()
            defer { folder.remove() }
            let load = try #require(await VerifiedLocalLoad.read(directory: folder.url))
            load.didLoad(Array(folder.weights.prefix(1)))
            try folder.flip(changed, at: 1)
            let after = await load.hashAfterLoad(modelID: "m")
            #expect(after != nil && after != load.digest, "\(changed)")
            #expect(after == WeightHasher.computeHash(snapshotDir: folder.url), "\(changed)")
        }
    }

    /// A load that reports no file (its own loader, mapped weights) keeps two
    /// full reads.
    @Test func aLoadThatChecksNothingKeepsTheSecondFullRead() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url))
        try folder.flip(folder.weights[0].lastPathComponent)
        #expect(await load.hashAfterLoad(modelID: "m") != load.digest)
    }

    @Test func anAddedOrRemovedFileChangesTheHash() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        let load = try #require(await VerifiedLocalLoad.read(directory: folder.url))
        load.didLoad(folder.weights)
        try folder.write("more", to: "model-extra.safetensors")
        // Naming a file the read did not verify exempts nothing.
        load.didLoad([folder["model-extra.safetensors"]])
        #expect(await load.hashAfterLoad(modelID: "m") != load.digest)
        try FileManager.default.removeItem(at: folder["model-extra.safetensors"])
        #expect(await load.hashAfterLoad(modelID: "m") == load.digest)
        try FileManager.default.removeItem(at: folder.weights[1])
        #expect(await load.hashAfterLoad(modelID: "m") != load.digest)
    }

    @Test func theFilesAreRegisteredOnlyWhileTheLoadLives() async throws {
        let folder = try Folder()
        defer { folder.remove() }
        var load = await VerifiedLocalLoad.read(directory: folder.url)
        #expect(load != nil)
        #expect(try WeightFileSources.source(for: folder.weights[0]) != nil)
        load = nil
        #expect(try WeightFileSources.source(for: folder.weights[0]) == nil)
    }

    @Test func onlyZeroRestoresTheTwoFullReads() {
        let key = "DARKBLOOM_LOCAL_VERIFIED_LOAD"
        #expect(!VerifiedLocalLoad.isEnabled(environment: [key: "0"]))
        #expect(VerifiedLocalLoad.isEnabled(environment: [key: "1"]))
        #expect(VerifiedLocalLoad.isEnabled(environment: [:]))
    }
}

extension TinyModelLoadTests {
    /// The same changes around a load through the real server and loader.
    @Suite("Local verified load")
    struct LocalVerifiedLoadCases {
        enum Change: String, CaseIterable, Sendable {
            case none
            /// One byte of the weight file, in place.
            case weightByte
            /// Another file under the weight file's name.
            case weightFile
            case config, tokenizer, addedWeights, removedWeights
        }
        enum Moment: String, CaseIterable, Sendable { case beforeTheLoad, afterTheWeights }

        /// What each change must lead to: the verified weights in the model, or
        /// no model.
        private static func loads(_ change: Change, _ moment: Moment) -> Bool {
            switch change {
            case .none: true
            // Read through the descriptor of the verified file.
            case .weightFile: true
            // Refused by its chunk digest; after the check its bytes are unused.
            case .weightByte: moment == .afterTheWeights
            // Read again after the load, whenever they changed.
            case .config, .tokenizer, .addedWeights, .removedWeights: false
            }
        }

        @Test(arguments: Change.allCases, Moment.allCases)
        func aChangeIsRefusedOrDoesNotReachTheModel(change: Change, moment: Moment) async throws {
            try await load(change, moment, mode: .plain)
        }

        /// The same where the load reads its weights from the file cache.
        @Test(arguments: Change.allCases, Moment.allCases)
        func aChangeToCachedFilesIsRefusedOrDoesNotReachTheModel(change: Change, moment: Moment) async throws {
            try await load(change, moment, mode: .fast)
        }

        /// The same where a start read the files early, beside the model before
        /// this one (`StartupWeightReading`). A change before the load comes
        /// after that read, and leads to exactly what it leads to today.
        @Test(arguments: Change.allCases, Moment.allCases)
        func aChangeAfterAnEarlyReadIsRefusedOrDoesNotReachTheModel(change: Change, moment: Moment) async throws {
            try await load(change, moment, mode: nil)
        }

        /// The same where the load takes the weights from the read that verified
        /// them (`HeldWeightTensors`): every change leads to exactly what it
        /// leads to without that.
        @Test(arguments: Change.allCases, Moment.allCases)
        func aChangeToHeldWeightsIsRefusedOrDoesNotReachTheModel(change: Change, moment: Moment) async throws {
            var mode = VerifiedReadMode.fast
            mode.holds = true
            let before = HeldWeightTensors.handOvers.loads
            try await load(change, moment, mode: mode)
            // Taken from memory unless the file had changed by then.
            let changed = moment == .beforeTheLoad && [.weightByte, .weightFile, .removedWeights].contains(change)
            #expect(HeldWeightTensors.handOvers.loads == before + (changed ? 0 : 1))
        }

        /// `mode` nil: the load takes an early read.
        private func load(_ change: Change, _ moment: Moment, mode: VerifiedReadMode?) async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 51)
            defer { checkpoint.remove() }
            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let snapshot = try checkpoint.resolvedSnapshot()
                let digest = try #require(WeightHasher.computeHash(snapshotDir: snapshot))
                let expected = try Self.embedding(in: snapshot.appendingPathComponent("model.safetensors"))
                let server = StandaloneServer(
                    config: StandaloneServerConfig(mtpMode: .off), models: [try checkpoint.scannedModelInfo()],
                    kvBudgetForTesting: ScriptedProviderMemory.budget(modelIDs: [modelID]))
                let reading = StartupWeightReading(environment: [
                    StartupWeightReading.earlyReadKey: "1", StartupWeightReading.manyReadersKey: "1",
                ])
                defer { reading.end() }
                if mode == nil {
                    await server.setStartupReading(reading)
                    let directory = try #require(ModelScanner.resolveLocalPath(modelID: modelID))
                    reading.willLoad("before", next: .init(id: modelID, directory: directory), nobodyIsServed: true)
                    reading.weightsAreInPlace { directory, _ in VerifiedWeightFiles.read(snapshotDir: directory) }
                    await Task.detached { reading.waitUntilRead() }.value
                    reading.willLoad(modelID, next: nil, nobodyIsServed: true)
                    if moment == .beforeTheLoad { try Self.apply(change, in: snapshot) }
                }
                await server.setVerifiedLoadTestHooks(.init(
                    readMode: mode, kept: { _, _ in true },
                    afterRead: { if mode != nil, moment == .beforeTheLoad { try Self.apply(change, in: $0) } },
                    afterWeights: { url in
                        if moment == .afterTheWeights {
                            #expect(throws: Never.self) { try Self.apply(change, in: url) }
                        }
                    }))

                guard Self.loads(change, moment) else {
                    await #expect(throws: (any Error).self) { try await server.ensureModelLoaded(modelID) }
                    #expect(await server.loadedModelIds().isEmpty)
                    #expect(!(await server.isLoadingAny))
                    return
                }
                try await server.ensureModelLoaded(modelID)
                let slot = try #require(await server.slots[modelID])
                #expect(slot.modelArtifactSHA256 == digest)
                let container = try #require(slot.container)
                let held = await container.perform { context in
                    Dictionary(uniqueKeysWithValues: context.model.parameters().flattened())[Self.key]?
                        .asType(.float32).asArray(Float.self)
                }
                #expect(held == expected)
            }
        }

        private static let key = "model.embed_tokens.weight"

        private static func embedding(in file: URL) throws -> [Float] {
            try #require(try MLX.loadArrays(url: file)[key]).asType(.float32).asArray(Float.self)
        }

        private static func apply(_ change: Change, in snapshot: URL) throws {
            let weights = snapshot.appendingPathComponent("model.safetensors")
            switch change {
            case .none: break
            case .weightByte:
                var bytes = try Data(contentsOf: weights)
                bytes[bytes.count - 3] ^= 0x5a
                let handle = try FileHandle(forWritingTo: weights)
                defer { try? handle.close() }
                try handle.write(contentsOf: bytes)
            case .weightFile:
                let other = try TinyModelCheckpoint(seed: 52)
                defer { other.remove() }
                try FileManager.default.removeItem(at: weights)
                try FileManager.default.copyItem(
                    at: other.snapshotsDirectory.appendingPathComponent(other.revision)
                        .appendingPathComponent("model.safetensors"),
                    to: weights)
            case .config:
                try Self.append(" ", to: snapshot.appendingPathComponent("config.json"))
            case .tokenizer:
                try Self.append(" ", to: snapshot.appendingPathComponent("tokenizer.json"))
            case .addedWeights:
                try Data("more".utf8).write(to: snapshot.appendingPathComponent("extra.safetensors"))
            case .removedWeights:
                try FileManager.default.removeItem(at: weights)
            }
        }

        private static func append(_ text: String, to file: URL) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }
    }
}

extension StandaloneServer {
    fileprivate func setVerifiedLoadTestHooks(_ hooks: VerifiedLocalLoad.TestHooks) {
        verifiedLoadTestHooks = hooks
    }

    fileprivate func setStartupReading(_ reading: StartupWeightReading) { startupReading = reading }
}
