import Foundation
import MLXLLM
import Testing

@testable import ProviderCore

@Suite("SSD load hashing follows model capability")
struct PrefixCacheLoadHashTests {
    @Test("Lightning default SSD activation always brackets model loading with fresh hashes", arguments: [
        "nvidia-nemotron-3.5-lightning",
        "EigenLabs/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-MLX-4bit-mtp",
        "nvidia-nemotron-3.5-lightning-hybrid8",
        "nvidia-nemotron-3.5-lightning-4bit-r1",
    ])
    func lightningLoadHashBracket(modelID: String) throws {
        let directory = try snapshot(#"{"model_type":"nemotron_h"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory, environment: [:]))
        #expect(!PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory,
            environment: [PrefixCachePolicy.environmentFlag: "0"]))
    }

    @Test("Bonsai default SSD activation requires fresh load hashes and respects opt-out", arguments: [
        "prism-ml/Ternary-Bonsai-2-27B-mlx-2bit",
        "EigenLabs/Ternary-Bonsai-2-27B-MLX-2bit", "ternary-bonsai-2-27b",
    ])
    func bonsaiLoadHashBracket(modelID: String) throws {
        let directory = try snapshot(#"{"model_type":"prism_hadamard_qwen35"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory, environment: [:]))
        #expect(!PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory,
            environment: [PrefixCachePolicy.environmentFlag: "0"]))
    }

    private func snapshot(_ config: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssd-load-hash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
        try Data("weights".utf8).write(to: directory.appendingPathComponent("model.safetensors"))
        return directory
    }

    @Test("Qwen text and wrapper configs ask the model's own SSD capability")
    func recurrentCapability() throws {
        for config in [
            #"{"model_type":"qwen3_5"}"#,
            #"{"model_type":"qwen3_5","text_config":{"model_type":"qwen3_5_text"}}"#,
            #"{"model_type":"qwen3_5_moe","text_config":{"num_experts":8}}"#,
        ] {
            let directory = try snapshot(config)
            defer { try? FileManager.default.removeItem(at: directory) }
            let model = try JSONDecoder().decode(Qwen35Configuration.self, from: Data(config.utf8))
            #expect(!model.cbv2Capabilities.supportsPrefixReuse)
            #expect(PrefixCachePolicy.requiresLoadHashBracket(modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: [:])
                == model.cbv2Capabilities.supportsRecurrentCheckpointReuse)
        }
    }

    @Test("changed, unknown, and unreadable configurations retain a fresh bracket")
    func noCachedExclusion() throws {
        let directory = try snapshot(#"{"model_type":"qwen3_5"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(PrefixCachePolicy.requiresLoadHashBracket(modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: [:]))
        for config in [#"{"model_type":"gpt_oss"}"#, #"{"model_type":"gemma4"}"#,
                       #"{"model_type":"future_model"}"#, #"{"model_type":"qwen3_5","text_config":false}"#, "invalid"] {
            try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
            #expect(PrefixCachePolicy.requiresLoadHashBracket(modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: [:]))
        }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("config.json"))
        #expect(PrefixCachePolicy.requiresLoadHashBracket(modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: [:]))
        #expect(!PrefixCachePolicy.requiresLoadHashBracket(
            modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: ["DARKBLOOM_PREFIX_CACHE": "0"]))
    }

    @Test("standalone skips disabled caching and brackets dense and MoE loads")
    func standaloneBracket() async throws {
        let directory = try snapshot(#"{"model_type":"qwen3_5_moe","text_config":{"num_experts":8}}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = StandaloneServer(models: [])
        let calls = HashCallRecorder()
        await server.setV2TestHooksForTesting(.init(
            computeWeightHash: { _, _ in calls.hash() },
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
        let required = PrefixCachePolicy.requiresLoadHashBracket(
            modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: ["DARKBLOOM_PREFIX_CACHE": "0"])
        for _ in 0..<2 {
            #expect(await server.computeStandaloneWeightHash(
                modelPath: directory, modelId: "test/qwen", required: required) == nil)
        }
        #expect(calls.count == 0)

        for config in [
            #"{"model_type":"qwen3_5"}"#,
            #"{"model_type":"qwen3_5_moe","text_config":{"num_experts":8}}"#,
        ] {
            try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
            let eligible = PrefixCachePolicy.requiresLoadHashBracket(modelId: "qwen3.5-35b-a3b", modelDirectory: directory, environment: [:])
            #expect(eligible)
            let pre = await server.computeStandaloneWeightHash(modelPath: directory, modelId: "test/qwen", required: eligible)
            let post = await server.computeStandaloneWeightHash(modelPath: directory, modelId: "test/qwen", required: eligible)
            #expect(pre != nil && pre == post)
        }
        #expect(calls.count == 4)
    }

    @Test(arguments: ["gemma-4-26b", "openai/gpt-oss-120b",
                      "openai/gpt-oss-20b", "mlx-community/gpt-oss-20b-MXFP4-Q8"])
    func uncachedReleaseModelsSkipSSDHashing(modelID: String) throws {
        let directory = try snapshot(#"{"model_type":"future_model"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory, environment: [:]))
        #expect(PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory,
            environment: [PrefixCachePolicy.environmentFlag: "1"]))
    }

    @Test("Gemma default models require fresh load hashing and honor the cache kill switch",
          arguments: ["gemma-4-26b-qat-4bit", "gemma-4-26b-8bit"])
    func gemmaQatDefaultHashBracket(modelID: String) throws {
        let directory = try snapshot(#"{"model_type":"gemma4"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory, environment: [:]))
        #expect(!PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory,
            environment: [PrefixCachePolicy.environmentFlag: "0"]))
    }

    @Test("GPT-OSS default brackets each standalone load and the cache disable skips hashing",
          arguments: ["gpt-oss-20b", "gpt-oss-120b"])
    func gptOssDefaultHashBracket(modelID: String) async throws {
        let directory = try snapshot(#"{"model_type":"gpt_oss"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = StandaloneServer(models: [])
        let calls = HashCallRecorder()
        await server.setV2TestHooksForTesting(.init(
            computeWeightHash: { _, _ in calls.hash() },
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
        for config in [#"{"model_type":"gpt_oss"}"#, "invalid"] {
            try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
            let required = PrefixCachePolicy.requiresLoadHashBracket(
                modelId: modelID, modelDirectory: directory, environment: [:])
            #expect(required)
            let pre = await server.computeStandaloneWeightHash(
                modelPath: directory, modelId: modelID, required: required)
            let post = await server.computeStandaloneWeightHash(
                modelPath: directory, modelId: modelID, required: required)
            #expect(pre != nil && pre == post)
        }
        #expect(calls.count == 4, "fresh hashes bracket every load, including an unreadable config")
        let disabled = PrefixCachePolicy.requiresLoadHashBracket(
            modelId: modelID, modelDirectory: directory,
            environment: [PrefixCachePolicy.environmentFlag: "0"])
        #expect(!disabled)
        #expect(await server.computeStandaloneWeightHash(
            modelPath: directory, modelId: modelID, required: disabled) == nil)
        #expect(calls.count == 4)
    }

    @Test("a failed standalone hash is retried rather than cached")
    func failedHashNotCached() async throws {
        let directory = try snapshot(#"{"model_type":"gpt_oss"}"#)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = StandaloneServer(models: [])
        let calls = HashCallRecorder(failFirst: true)
        await server.setV2TestHooksForTesting(.init(
            computeWeightHash: { _, _ in calls.hash() },
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
        #expect(await server.computeStandaloneWeightHash(modelPath: directory, modelId: "test/gpt", required: true) == nil)
        #expect(await server.computeStandaloneWeightHash(modelPath: directory, modelId: "test/gpt", required: true) != nil)
        #expect(calls.count == 2)
    }
}

private final class HashCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let failFirst: Bool
    init(failFirst: Bool = false) { self.failFirst = failFirst }
    var count: Int { lock.withLock { calls } }
    func hash() -> String? {
        lock.withLock {
            calls += 1
            return failFirst && calls == 1 ? nil : String(repeating: "a", count: 64)
        }
    }
}
