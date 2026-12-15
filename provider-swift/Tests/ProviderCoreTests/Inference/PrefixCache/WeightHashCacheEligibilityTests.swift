import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import Testing

@testable import ProviderCore

private final class CacheHashStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }

    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct CacheHashStubProcessorError: Error {}

private struct CacheHashStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput {
        throw CacheHashStubProcessorError()
    }
}

/// A catalog whose cached entry a forced refresh replaces.
private actor RefreshingCatalog: SpecDecCatalogLooking {
    private var cached: CatalogModel?
    private let refreshed: CatalogModel?
    private(set) var refreshes = 0

    init(cached: CatalogModel?, refreshed: CatalogModel?) {
        self.cached = cached
        self.refreshed = refreshed
    }

    private func entry(_ id: String) -> CatalogModel? { cached?.id == id ? cached : nil }

    func cachedModel(id: String) -> CatalogModel? { entry(id) }

    func model(id: String) async throws -> CatalogModel? { entry(id) }

    func freshModel(id: String) async throws -> CatalogModel? {
        refreshes += 1
        cached = refreshed
        return entry(id)
    }
}

// Every serving load reads its weights in full once, checks the digest against
// the accepted digests and registers the files, so the load and every later
// load of its parts read only verified bytes
// (`ProviderLoop+LoadedWeightVerification`, `VerifiedWeightFiles`). These cases
// drive that policy with real snapshot files and a stub container;
// `TinyModelLoadTests` runs it through a real load.
@Suite("Loaded weight verification")
struct WeightHashCacheEligibilityTests {
    private static let modelID = "test/cache-hash-model"

    private func makeLoop(
        modelHash: String? = "stale-observable-hash", catalog: (any SpecDecCatalogLooking)? = nil
    ) async throws -> ProviderLoop {
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: HardwareInfo(
                machineModel: "Mac16,5",
                chipName: "Apple M4 Max",
                chipFamily: .m4,
                chipTier: .max,
                memoryGb: 128,
                memoryAvailableGb: 124,
                cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40,
                memoryBandwidthGbs: 546),
            models: [ModelInfo(
                id: Self.modelID,
                modelType: "gpt_oss",
                sizeBytes: 1,
                estimatedMemoryGb: 1,
                weightHash: modelHash)],
            config: ProviderConfig(
                provider: ProviderSettings(name: "cache-hash-test", memoryReserveGB: 1),
                backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 1),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)),
            modelHashes: modelHash.map { [Self.modelID: $0] } ?? [:])
        let loop = try ProviderLoop(config: config, attestationSigner: nil)
        // No catalog fetch leaves this process unless a case supplies one.
        await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: catalog))
        return loop
    }

    private func makeSnapshot(_ label: String, weights: String = "weights-before") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-hash-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gpt_oss"}"#.utf8)
            .write(to: root.appendingPathComponent("config.json"))
        try Data(weights.utf8)
            .write(to: root.appendingPathComponent("model.safetensors"))
        return root
    }

    private func makeNewcomer() -> EngineV2NewcomerBox {
        EngineV2NewcomerBox(ModelContainer(
            context: ModelContext(
                configuration: ModelConfiguration(id: Self.modelID),
                model: CacheHashStubLanguageModel(),
                processor: CacheHashStubProcessor(),
                tokenizer: StubBridgeTokenizer()
            )))
    }

    private func catalogModel(weightHash: String?) -> CatalogModel {
        CatalogModel(id: Self.modelID, s3Name: "cache-hash", displayName: "Cache hash", sizeGb: 1,
                     weightHash: weightHash)
    }

    /// Same-length bytes over the snapshot's weights, with their time restored.
    private func rewriteWeightsKeepingSizeAndTime(_ snapshot: URL, with weights: String) throws {
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(
            snapshot.appendingPathComponent("model.safetensors"), with: Data(weights.utf8))
    }

    /// A snapshot laid out as the Hugging Face cache lays it out: names that
    /// link into a blob store, a nested weight file and a file outside the
    /// integrity set.
    private func makeLinkedSnapshot(_ label: String) throws -> (root: URL, snapshot: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-hash-\(label)-\(UUID().uuidString)", isDirectory: true)
        let blobs = root.appendingPathComponent("blobs", isDirectory: true)
        let snapshot = root.appendingPathComponent("snapshots/rev", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: snapshot.appendingPathComponent("vision"), withIntermediateDirectories: true)
        try Data("linked-weights".utf8).write(to: blobs.appendingPathComponent("weights-blob"))
        try FileManager.default.createSymbolicLink(
            at: snapshot.appendingPathComponent("model.safetensors"),
            withDestinationURL: blobs.appendingPathComponent("weights-blob"))
        try Data(#"{"model_type":"gpt_oss"}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data("vision-weights".utf8).write(to: snapshot.appendingPathComponent("vision/tower.safetensors"))
        try Data("notes".utf8).write(to: snapshot.appendingPathComponent("README.md"))
        return (root, snapshot)
    }

    @Test("the verified read gives the weight hasher's digest")
    func verifiedReadDigestIsTheWeightHashersDigest() throws {
        let (root, snapshot) = try makeLinkedSnapshot("digest")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try #require(VerifiedWeightFiles.read(snapshotDir: snapshot))
        #expect(files.digest == WeightHasher.computeHash(snapshotDir: snapshot))
        let single = try #require(VerifiedWeightFiles.read(snapshotDir: snapshot, workers: 1))
        #expect(single.digest == files.digest)
        #expect(VerifiedWeightFiles.read(snapshotDir: root.appendingPathComponent("missing")) == nil)
    }

    @Test("every read reads the bytes: a same-size edit with its time restored changes the digest")
    func readsBytesNotMetadata() async throws {
        let path = try makeSnapshot("metadata")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop(modelHash: nil)
        let before = try #require(try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path))
        #expect(await loop.hasVerifiedWeightFilesForTesting(Self.modelID))
        try rewriteWeightsKeepingSizeAndTime(path, with: "weights-after!")
        let after = try #require(try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path))
        #expect(after != before)
        #expect(after == WeightHasher.computeHash(snapshotDir: path))
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("the pre-load read must be an accepted digest")
    func preLoadReadMustBeAccepted() async throws {
        let path = try makeSnapshot("accepted")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))

        // The registered digest of the resolved revision is accepted.
        let registered = try await makeLoop(modelHash: digest)
        #expect(await registered.acceptedWeightDigests(modelId: Self.modelID) == [digest])
        try await registered.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest)

        // Another digest, or no readable digest, fails as a recorded load
        // failure, and registers no files.
        let other = try await makeLoop()
        for read in [digest, nil] {
            do {
                try await other.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: read)
                Issue.record("an unaccepted read was accepted")
            } catch {
                // The ordinary load failure: transient to the coordinator, which reroutes.
                #expect(ProviderLoop.loadErrorStatusCode(for: error) == 503)
            }
            #expect(await other.modelLoadingLastLoadError()?.model == Self.modelID)
        }
        await #expect(throws: InferenceError.self) {
            _ = try await other.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        }
        #expect(!(await other.hasVerifiedWeightFilesForTesting(Self.modelID)))

        // A model with no accepted digest passes.
        let unregistered = try await makeLoop(modelHash: nil)
        #expect(await unregistered.acceptedWeightDigests(modelId: Self.modelID).isEmpty)
        try await unregistered.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest)
    }

    @Test("a newer catalog revision is accepted after one catalog refresh")
    func catalogRefreshAcceptsNewRevision() async throws {
        let path = try makeSnapshot("catalog")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))
        let catalog = RefreshingCatalog(
            cached: catalogModel(weightHash: "old-catalog-digest"),
            refreshed: catalogModel(weightHash: digest.uppercased()))
        let loop = try await makeLoop(catalog: catalog)
        #expect(await loop.acceptedWeightDigests(modelId: Self.modelID)
            == ["stale-observable-hash", "old-catalog-digest"])
        try await loop.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest)
        #expect(await catalog.refreshes == 1)
        #expect(await loop.acceptedWeightDigests(modelId: Self.modelID).contains(digest))
    }

    @Test("while registered, tensors read later fail if their bytes changed after the verified read")
    func registeredReadsAreBoundToTheVerifiedBytes() async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let path = try makeSnapshot("bound")
        defer { try? FileManager.default.removeItem(at: path) }
        let weights = path.appendingPathComponent("model.safetensors")
        try MLX.save(arrays: ["w": MLXArray((0 ..< 64).map(Float.init))], url: weights)
        let tower = path.appendingPathComponent("tower.safetensors")
        try MLX.save(arrays: ["t": MLXArray((0 ..< 64).map(Float.init))], url: tower)
        let head = path.appendingPathComponent("head.safetensors")
        try MLX.save(arrays: ["h": MLXArray((0 ..< 64).map(Float.init))], url: head)
        let loop = try await makeLoop(modelHash: nil)
        let digest = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)

        // Unchanged bytes load through the verified reader.
        #expect(try WeightFileSources.source(for: weights) != nil)
        let loaded = try loadArrays(url: weights)
        #expect(loaded["w"]?.asArray(Float.self) == (0 ..< 64).map(Float.init))

        // An absent optional file reads as missing, not as a refusal.
        let generation = path.appendingPathComponent("generation_config.json")
        #expect(throws: CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: generation.path])) {
            _ = try WeightFileSources.source(for: generation)
        }
        #expect((try? weightFileContents(of: generation)) == nil)
        #expect(await loop.verifiedWeightReadFailure(Self.modelID) == nil)

        // The same name, size and time with other tensor bytes: a part loaded
        // later (a lazily built tower, an MTP head) fails at evaluation, and
        // the refusal is the load failure the provider reports.
        var edited = try Data(contentsOf: tower)
        edited[edited.count - 1] ^= 0x01
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(tower, with: edited)
        #expect(throws: (any Error).self) {
            try withError { error in
                let arrays = try loadArrays(url: tower)
                eval(Array(arrays.values))
                try error.check()
            }
        }
        #expect(await loop.verifiedWeightReadFailure(Self.modelID) != nil)

        // A weight file added to the snapshot after the read is refused; files
        // outside the integrity set or the snapshot read as before.
        let added = path.appendingPathComponent("extra.safetensors")
        try Data("extra".utf8).write(to: added)
        #expect(throws: VerifiedWeightFileError.unverified(path: added.path)) {
            _ = try WeightFileSources.source(for: added)
        }
        #expect(try WeightFileSources.source(for: path.appendingPathComponent("notes.txt")) == nil)
        #expect(try WeightFileSources.source(for: FileManager.default.temporaryDirectory
            .appendingPathComponent("elsewhere.safetensors")) == nil)

        // The load kept the first file's only chunk as a verified copy, so a
        // change is not seen; completing the load frees the copy and the
        // descriptor, and the next read reopens and checks the file again.
        var changed = try Data(contentsOf: weights)
        changed[changed.count - 1] ^= 0x01
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(weights, with: changed)
        #expect(try loadArrays(url: weights)["w"]?.asArray(Float.self) == (0 ..< 64).map(Float.init))
        _ = await loop.publishLoadedWeights(modelId: Self.modelID, digest: digest)
        #expect(try loadArrays(url: head)["h"]?.asArray(Float.self) == (0 ..< 64).map(Float.init))
        #expect(throws: (any Error).self) {
            try withError { error in
                eval(Array(try loadArrays(url: weights).values))
                try error.check()
            }
        }

        // Unload drops the registration: the file is read from disk again.
        await loop.dropVerifiedWeights(Self.modelID)
        #expect(!(await loop.hasVerifiedWeightFilesForTesting(Self.modelID)))
        #expect(try WeightFileSources.source(for: weights) == nil)
        #expect(try WeightFileSources.source(for: added) == nil)
    }

    @Test("the verified read takes block digests of a snapshot's per-layer n-gram tables")
    func nGramTableRowsGetBlockDigests() async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let path = try makeSnapshot("ngram")
        defer { try? FileManager.default.removeItem(at: path) }
        let table = "language_model.model.layers.0.ple.ple_embedding.ngram_embedding.shards.0"
        let shardName = "model-00001-of-00001.safetensors"
        let shard = path.appendingPathComponent(shardName)
        try MLX.save(
            arrays: [
                "\(table).weight": MLXArray((0 ..< 40_000).map(UInt32.init), [2000, 20]),
                "\(table).scales": MLXArray.ones([2000, 4], dtype: .bfloat16),
                "\(table).biases": MLXArray.zeros([2000, 4], dtype: .bfloat16),
                "model.norm.weight": MLXArray.ones([64]),
            ], url: shard)
        let weightMap = [
            "\(table).weight", "\(table).scales", "\(table).biases", "model.norm.weight",
        ].reduce(into: [String: String]()) { $0[$1] = shardName }
        try JSONSerialization.data(withJSONObject: ["weight_map": weightMap])
            .write(to: path.appendingPathComponent("model.safetensors.index.json"))
        let ranges = try #require(
            try Qwen4ExpPLETableRanges.byteRanges(inSnapshot: path)[shardName])
        #expect(ranges.count == 3)

        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        let source = try #require(
            try WeightFileSources.source(for: shard) as? any WeightFileDigestSource)
        for range in ranges { #expect(source.chunkDigests.blocks.covers(range)) }
        let other = try #require(
            try WeightFileSources.source(for: path.appendingPathComponent("model.safetensors"))
                as? any WeightFileDigestSource)
        #expect(other.chunkDigests.blocks.isEmpty)
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("a snapshot linked into a blob store is bound under every name of its files")
    func linkedSnapshotReadsAreBound() async throws {
        let (root, snapshot) = try makeLinkedSnapshot("linked")
        defer { try? FileManager.default.removeItem(at: root) }
        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: snapshot)
        let names = [
            snapshot.appendingPathComponent("model.safetensors"),
            snapshot.appendingPathComponent("vision/tower.safetensors"),
            root.appendingPathComponent("blobs/weights-blob"),
            snapshot.appendingPathComponent("vision/../model.safetensors"),
        ]
        for name in names { #expect(try WeightFileSources.source(for: name) != nil) }
        #expect(try WeightFileSources.source(for: snapshot.appendingPathComponent("README.md")) == nil)
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("captured tokenizer and config bytes must be the verified bytes")
    func capturedArtifactsMustBeVerified() async throws {
        let path = try makeSnapshot("artifacts")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop(modelHash: nil)
        _ = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        _ = try VerifiedModelArtifacts.captureVerified(from: path)

        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(
            path.appendingPathComponent("config.json"), with: Data(#"{"model_type":"gpt_osz"}"#.utf8))
        #expect(throws: VerifiedWeightFileError.artifactMismatch(name: "config.json")) {
            _ = try VerifiedModelArtifacts.captureVerified(from: path)
        }
        // A tokenizer file added after the read was not verified either.
        try ModelLoadingFixtures.rewriteKeepingSizeAndTime(
            path.appendingPathComponent("config.json"), with: Data(#"{"model_type":"gpt_oss"}"#.utf8))
        try Data("{}".utf8).write(to: path.appendingPathComponent("tokenizer_config.json"))
        #expect(throws: VerifiedWeightFileError.artifactMismatch(name: "tokenizer_config.json")) {
            _ = try VerifiedModelArtifacts.captureVerified(from: path)
        }

        // Without a registered read the capture is unchanged.
        await loop.dropVerifiedWeights(Self.modelID)
        _ = try VerifiedModelArtifacts.captureVerified(from: path)
    }

    @Test("a completed load publishes its digest")
    func completedLoadPublishesItsDigest() async throws {
        let path = try makeSnapshot("matching")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))
        let loop = try await makeLoop(catalog: RefreshingCatalog(
            cached: catalogModel(weightHash: digest), refreshed: nil))
        let read = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        #expect(read == digest)
        // Nothing is published before the load completes.
        #expect(await loop.liveModelHashForTesting(Self.modelID) == "stale-observable-hash")
        #expect(await loop.publishLoadedWeights(modelId: Self.modelID, digest: read) == digest)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == digest)
        await loop.dropVerifiedWeights(Self.modelID)
    }

    @Test("an unreadable read of an unverified model serves cold without publishing")
    func unreadableUnverifiedModelServesCold() async throws {
        let path = try makeSnapshot("missing")
        try FileManager.default.removeItem(at: path)
        let loop = try await makeLoop(modelHash: nil)
        let read = try await loop.readVerifiedWeights(modelId: Self.modelID, modelPath: path)
        #expect(read == nil)
        #expect(!(await loop.hasVerifiedWeightFilesForTesting(Self.modelID)))
        let newcomer = makeNewcomer()

        let verified = await loop.publishLoadedWeights(modelId: Self.modelID, digest: read)

        #expect(verified == nil)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == nil)
        #expect(await loop.modelHashForTesting(Self.modelID) == nil)
        #expect(await loop.isModelAdvertised(Self.modelID))
        #expect(await loop.advertisedModelWeightHashForTesting(Self.modelID) == nil)
        #expect(await loop.loadedModelHashesSnapshotForTesting()[Self.modelID] == nil)

        await loop.installModelSlotForTesting(
            modelId: Self.modelID,
            container: try #require(newcomer.container),
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            engineV2: makeInertStubBridge(modelId: Self.modelID).bridge)
        #expect(await loop.loadedModelHashesSnapshotForTesting()[Self.modelID] == "")
    }
}
