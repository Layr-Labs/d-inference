import Foundation
import MLX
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

// Every serving load reads the full digest before and after its container
// load (`ProviderLoop+LoadedWeightVerification`). These cases drive that policy
// with real snapshot files and a stub container; `TinyModelLoadTests` runs it
// through a real load.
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

    /// Rewrite the weights with other bytes of the same length and put the
    /// original modification time back. The time is first pinned to a whole
    /// second, which the file system restores exactly.
    private func rewriteKeepingSizeAndTime(_ snapshot: URL, with weights: String) throws {
        let file = snapshot.appendingPathComponent("model.safetensors")
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = try #require(attributes[.size] as? UInt64)
        #expect(attributes[.modificationDate] as? Date == modified)
        #expect(UInt64(weights.utf8.count) == size)
        try Data(weights.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(after[.size] as? UInt64 == size)
        #expect(after[.modificationDate] as? Date == modified)
    }

    @Test("every capture reads the bytes: a same-size edit with its time restored changes the digest")
    func captureReadsBytesNotMetadata() async throws {
        let path = try makeSnapshot("metadata")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop()
        let before = try #require(try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path))
        try rewriteKeepingSizeAndTime(path, with: "weights-after!")
        let after = try #require(try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path))
        #expect(after != before)
        #expect(after == WeightHasher.computeHash(snapshotDir: path))
    }

    @Test("the pre-load read must be an accepted digest")
    func preLoadReadMustBeAccepted() async throws {
        let path = try makeSnapshot("accepted")
        defer { try? FileManager.default.removeItem(at: path) }
        let digest = try #require(WeightHasher.computeHash(snapshotDir: path))

        // The registered digest of the resolved revision is accepted.
        let registered = try await makeLoop(modelHash: digest)
        #expect(await registered.acceptedWeightDigests(modelId: Self.modelID) == [digest])
        #expect(try await registered.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest))

        // Another digest, or no readable digest, fails as a recorded load failure.
        let other = try await makeLoop()
        for read in [digest, nil] {
            do {
                _ = try await other.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: read)
                Issue.record("an unaccepted read was accepted")
            } catch {
                // The ordinary load failure: transient to the coordinator, which reroutes.
                #expect(ProviderLoop.loadErrorStatusCode(for: error) == 503)
            }
            #expect(await other.modelLoadingLastLoadError()?.model == Self.modelID)
        }

        // A model with no accepted digest is read but not checked here.
        let unregistered = try await makeLoop(modelHash: nil)
        #expect(await unregistered.acceptedWeightDigests(modelId: Self.modelID).isEmpty)
        #expect(try await unregistered.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest) == false)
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
        #expect(try await loop.requireAcceptedWeightDigest(modelId: Self.modelID, preLoadHash: digest))
        #expect(await catalog.refreshes == 1)
        #expect(await loop.acceptedWeightDigests(modelId: Self.modelID).contains(digest))
    }

    @Test("matching reads publish only after the load closes")
    func matchingReadsPublishAfterTheLoad() async throws {
        let path = try makeSnapshot("matching")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop()
        let pre = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == "stale-observable-hash")
        let post = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        let newcomer = makeNewcomer()

        let verified = try await loop.finalizeLoadedWeights(
            modelId: Self.modelID, preLoadHash: pre, postLoadHash: post,
            verificationRequired: true, newcomer: newcomer)

        #expect(verified != nil)
        #expect(verified == pre)
        #expect(newcomer.container != nil)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == verified)
    }

    @Test("bytes that change during the load fail it and release the container")
    func changedBytesFailTheLoad() async throws {
        let path = try makeSnapshot("changed", weights: "aaaaaaaaaaaaaa")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop()
        let pre = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        try rewriteKeepingSizeAndTime(path, with: "bbbbbbbbbbbbbb")
        let post = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        #expect(pre != post)
        let newcomer = makeNewcomer()

        await #expect(throws: InferenceError.self) {
            _ = try await loop.finalizeLoadedWeights(
                modelId: Self.modelID, preLoadHash: pre, postLoadHash: post,
                verificationRequired: false, newcomer: newcomer)
        }
        #expect(newcomer.container == nil)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == "stale-observable-hash")
        #expect(await loop.modelLoadingLastLoadError()?.model == Self.modelID)
    }

    @Test("an unreadable post-load read fails a verified model's load")
    func unreadableReadFailsVerifiedLoad() async throws {
        let path = try makeSnapshot("missing-verified")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop()
        let pre = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        try FileManager.default.removeItem(at: path)
        let post = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        #expect(post == nil)
        let newcomer = makeNewcomer()

        await #expect(throws: InferenceError.self) {
            _ = try await loop.finalizeLoadedWeights(
                modelId: Self.modelID, preLoadHash: pre, postLoadHash: post,
                verificationRequired: true, newcomer: newcomer)
        }
        #expect(newcomer.container == nil)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == "stale-observable-hash")
    }

    @Test("an unreadable post-load read of an unverified model serves cold without publishing")
    func unavailablePostHashServesCold() async throws {
        let path = try makeSnapshot("missing")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop()
        let pre = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        try FileManager.default.removeItem(at: path)
        let post = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        #expect(post == nil)
        let newcomer = makeNewcomer()

        let verified = try await loop.finalizeLoadedWeights(
            modelId: Self.modelID, preLoadHash: pre, postLoadHash: post,
            verificationRequired: false, newcomer: newcomer)

        #expect(verified == nil)
        #expect(newcomer.container != nil)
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

    @Test("an unreadable pre-load read of an unverified model serves cold without publishing")
    func unavailablePreHashServesCold() async throws {
        let path = try makeSnapshot("missing-pre")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try await makeLoop()
        let post = try await loop.captureWeightHash(modelId: Self.modelID, modelPath: path)
        #expect(post != nil)
        let newcomer = makeNewcomer()

        let verified = try await loop.finalizeLoadedWeights(
            modelId: Self.modelID, preLoadHash: nil, postLoadHash: post,
            verificationRequired: false, newcomer: newcomer)

        #expect(verified == nil)
        #expect(newcomer.container != nil)
        #expect(await loop.liveModelHashForTesting(Self.modelID) == nil)
        #expect(await loop.modelHashForTesting(Self.modelID) == nil)
        #expect(await loop.isModelAdvertised(Self.modelID))
        #expect(await loop.advertisedModelWeightHashForTesting(Self.modelID) == nil)
    }
}
