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

@Suite("SSD cache weight-hash eligibility")
struct WeightHashCacheEligibilityTests {
    private func makeLoop(
        modelHash: String = "stale-observable-hash",
        fingerprint: String = "old-fingerprint"
    ) throws -> ProviderLoop {
        let modelID = "test/cache-hash-model"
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
                id: modelID,
                modelType: "gpt_oss",
                sizeBytes: 1,
                estimatedMemoryGb: 1,
                weightHash: modelHash)],
            config: ProviderConfig(
                provider: ProviderSettings(name: "cache-hash-test", memoryReserveGB: 1),
                backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 1),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)),
            modelHashes: [modelID: modelHash],
            modelHashFingerprints: [modelID: fingerprint])
        return try ProviderLoop(
            config: config,
            attestationSigner: nil)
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
                configuration: ModelConfiguration(id: "test/cache-hash-model"),
                model: CacheHashStubLanguageModel(),
                processor: CacheHashStubProcessor(),
                tokenizer: StubBridgeTokenizer()
            )))
    }

    @Test("matching real artifact hashes publish only after the load bracket closes")
    func matchingArtifactsPublishAfterValidation() async throws {
        let modelID = "test/cache-hash-model"
        let path = try makeSnapshot("matching")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try makeLoop()
        let pre = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        #expect(await loop.liveModelHashForTesting(modelID) == "stale-observable-hash")
        let post = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        let newcomer = makeNewcomer()

        let accepted = try await loop.finalizeReusableSSDLoadForTesting(
            modelId: modelID,
            preLoad: pre,
            postLoad: post,
            newcomer: newcomer)

        #expect(accepted == pre.hash)
        #expect(accepted == post.hash)
        #expect(newcomer.container != nil)
        #expect(await loop.liveModelHashForTesting(modelID) == accepted)
    }

    @Test("connected Qwen retains fresh bracketing despite an existing metadata hash cache")
    func recurrentRuntimeAttestationStillHashes() async throws {
        let modelID = "test/cache-hash-model"
        let path = try makeSnapshot("qwen-attestation")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data(#"{"model_type":"qwen3_5"}"#.utf8)
            .write(to: path.appendingPathComponent("config.json"))
        let weights = path.appendingPathComponent("model.safetensors")
        // A whole-second timestamp survives Foundation's stat/set round trip.
        let originalDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: weights.path)
        let initialLoop = try makeLoop()
        let initial = try await initialLoop.captureWeightHashForTesting(
            modelId: modelID, modelPath: path)
        let priorHash = try #require(initial.hash)
        let loop = try makeLoop(
            modelHash: priorHash, fingerprint: try #require(initial.fingerprint))
        try Data("weights-after!".utf8).write(to: weights)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: weights.path)

        // Confirm this mutation really defeats the ordinary metadata cache.
        let cached = try await loop.captureWeightHashForTesting(modelId: modelID, modelPath: path)
        #expect(cached.hash == priorHash)
        #expect(!cached.recomputed)
        // Explicit opt-in on this synthetic model keeps fresh reads and delayed
        // publication, independently of the local configuration probe.
        let connectedRequiresFresh = PrefixCachePolicy.isEnabled(
            modelId: modelID, environment: [PrefixCachePolicy.environmentFlag: "1"])
        let pre = try await loop.captureWeightHashForTesting(
            modelId: modelID, modelPath: path, requireFreshCryptographicHash: connectedRequiresFresh)
        let post = try await loop.captureWeightHashForTesting(
            modelId: modelID, modelPath: path, requireFreshCryptographicHash: connectedRequiresFresh)
        #expect(pre.recomputed && post.recomputed)
        #expect(pre.hash != priorHash && pre.hash == post.hash)
        #expect(await loop.liveModelHashForTesting(modelID) == priorHash)
        let accepted = try await loop.finalizeReusableSSDLoadForTesting(
            modelId: modelID, preLoad: pre, postLoad: post, newcomer: makeNewcomer())
        #expect(accepted == post.hash)
        #expect(await loop.liveModelHashForTesting(modelID) == accepted)
    }

    @Test("real artifact replacement aborts and releases before publication")
    func changedArtifactsAbortLoad() async throws {
        let modelID = "test/cache-hash-model"
        let path = try makeSnapshot("changed", weights: "aaaaaaaaaaaaaa")
        defer { try? FileManager.default.removeItem(at: path) }
        let weights = path.appendingPathComponent("model.safetensors")
        let originalDate = try #require(
            try weights.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate)
        let loop = try makeLoop()
        let pre = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)

        // Keep the path and byte length stable while replacing the bytes.
        try Data("bbbbbbbbbbbbbb".utf8).write(to: weights)
        try FileManager.default.setAttributes(
            [.modificationDate: originalDate],
            ofItemAtPath: weights.path)
        let post = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        #expect(pre.hash != post.hash)
        let newcomer = makeNewcomer()

        await #expect(throws: InferenceError.self) {
            _ = try await loop.finalizeReusableSSDLoadForTesting(
                modelId: modelID,
                preLoad: pre,
                postLoad: post,
                newcomer: newcomer)
        }
        #expect(newcomer.container == nil)
        // No copy of the model is loaded, so the earlier hash leaves every
        // live view, and the replaced files' hash is never published.
        #expect(await loop.liveModelHashForTesting(modelID) == nil)
        #expect(await loop.liveModelHashForTesting(modelID) != post.hash)
        #expect(await loop.modelHashForTesting(modelID) == nil)
        #expect(await loop.advertisedModelWeightHashForTesting(modelID) == nil)
    }

    @Test("real artifact replacement keeps the hash of a slot a concurrent load installed")
    func changedArtifactsKeepInstalledSlotHash() async throws {
        let modelID = "test/cache-hash-model"
        let path = try makeSnapshot("changed-installed", weights: "aaaaaaaaaaaaaa")
        defer { try? FileManager.default.removeItem(at: path) }
        let weights = path.appendingPathComponent("model.safetensors")
        let originalDate = try #require(
            try weights.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate)
        let loop = try makeLoop()
        // A concurrent load installed a slot meanwhile: its weights in memory
        // are the verified build.
        let installed = makeNewcomer()
        await loop.installModelSlotForTesting(
            modelId: modelID,
            container: try #require(installed.container),
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            engineV2: makeInertStubBridge(modelId: modelID).bridge)
        let pre = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)

        try Data("bbbbbbbbbbbbbb".utf8).write(to: weights)
        try FileManager.default.setAttributes(
            [.modificationDate: originalDate],
            ofItemAtPath: weights.path)
        let post = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        #expect(pre.hash != post.hash)
        let newcomer = makeNewcomer()

        await #expect(throws: InferenceError.self) {
            _ = try await loop.finalizeReusableSSDLoadForTesting(
                modelId: modelID,
                preLoad: pre,
                postLoad: post,
                newcomer: newcomer)
        }
        #expect(newcomer.container == nil)
        #expect(await loop.liveModelHashForTesting(modelID) == "stale-observable-hash")
        #expect(await loop.liveModelHashForTesting(modelID) != post.hash)
    }

    @Test("unavailable real post-load hash serves cold without publishing")
    func unavailablePostHashServesCold() async throws {
        let modelID = "test/cache-hash-model"
        let path = try makeSnapshot("missing")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try makeLoop()
        let pre = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        try FileManager.default.removeItem(at: path)
        let post = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        #expect(post.hash == nil)
        let newcomer = makeNewcomer()

        let accepted = try await loop.finalizeReusableSSDLoadForTesting(
            modelId: modelID,
            preLoad: pre,
            postLoad: post,
            newcomer: newcomer)

        #expect(accepted == nil)
        #expect(newcomer.container != nil)
        #expect(await loop.liveModelHashForTesting(modelID) == nil)
        #expect(await loop.modelHashForTesting(modelID) == nil)
        #expect(await loop.isModelAdvertised(modelID))
        #expect(await loop.advertisedModelWeightHashForTesting(modelID) == nil)
        #expect(await loop.loadedModelHashesSnapshotForTesting()[modelID] == nil)

        await loop.installModelSlotForTesting(
            modelId: modelID,
            container: try #require(newcomer.container),
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            engineV2: makeInertStubBridge(modelId: modelID).bridge)
        #expect(await loop.loadedModelHashesSnapshotForTesting()[modelID] == "")
    }

    @Test("unavailable real pre-load hash serves cold without publishing")
    func unavailablePreHashServesCold() async throws {
        let modelID = "test/cache-hash-model"
        let path = try makeSnapshot("missing-pre")
        defer { try? FileManager.default.removeItem(at: path) }
        let loop = try makeLoop()
        let pre = ProviderLoop.WeightHashSnapshot(
            fingerprint: nil, hash: nil, recomputed: true)
        let post = try await loop.captureWeightHashForTesting(
            modelId: modelID,
            modelPath: path,
            requireFreshCryptographicHash: true)
        #expect(post.hash != nil)
        let newcomer = makeNewcomer()

        let accepted = try await loop.finalizeReusableSSDLoadForTesting(
            modelId: modelID,
            preLoad: pre,
            postLoad: post,
            newcomer: newcomer)

        #expect(accepted == nil)
        #expect(newcomer.container != nil)
        #expect(await loop.liveModelHashForTesting(modelID) == nil)
        #expect(await loop.modelHashForTesting(modelID) == nil)
        #expect(await loop.isModelAdvertised(modelID))
        #expect(await loop.advertisedModelWeightHashForTesting(modelID) == nil)
    }
}
