// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B (`qwen4_moe`) takes the qualified native Qwen4 defaults under
/// its exact IDs: the engine listing, automatic paged KV, the SSD prefix cache,
/// its native 1,048,576-token window, native tool framing, its card's sampling
/// defaults and its own effort levels. Other IDs of the architecture do not.
@Suite("Qwen4-35B-A3B identity and serving policy")
struct Qwen4MoESupportPolicyTests {
    static let qualified = [
        Qwen4ModelIdentity.qwen4MoERegistryModelID, Qwen4ModelIdentity.qwen4MoEArtifactModelID,
        Qwen4ModelIdentity.qwen4MoEUpstreamModelID,
    ]

    @Test(arguments: qualified)
    func qualifiedIDsTakeTheNativeQwen4Defaults(id: String) {
        #expect(Qwen4SupportPolicy.isOwnedModelID(id))
        #expect(EngineV2SupportedModels.isQwen4ExpListingModelID(id))
        #expect(EngineV2KVBackendPolicy.preferredBackend(selection: .auto, modelID: id) == .paged)
        #expect(EngineV2KVBackendPolicy.preferredBackend(selection: .contiguous, modelID: id) == .contiguous)
        #expect(PrefixCachePolicy.isEnabled(modelId: id, environment: [:]))
        #expect(!PrefixCachePolicy.isEnabled(modelId: id, environment: [PrefixCachePolicy.environmentFlag: "0"]))
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(EngineV2SupportedModels.isSupported(model: ModelInfo(
                id: id, modelType: type, sizeBytes: 1, estimatedMemoryGb: 1)))
        }
    }

    @Test func otherSpellingsOfTheArchitectureGetNoDefaults() {
        for other in ["Qwen/Qwen4-35B-A3B", "QWEN4-35B-A3B", "qwen4-35b-a3b-mtp", " qwen4-35b-a3b",
                      "mlx-community/qwen4-35b-a3b-oq4e-mtp", "EigenLabs/Qwen4-35B-A3B-MLX-4bit",
                      "qwen4_moe", "other/qwen4-35b-a3b"] {
            #expect(!Qwen4SupportPolicy.isOwnedModelID(other), "\(other)")
            #expect(!EngineV2SupportedModels.isQwen4ExpListingModelID(other), "\(other)")
            #expect(EngineV2KVBackendPolicy.preferredBackend(selection: .auto, modelID: other) == .contiguous)
            #expect(!PrefixCachePolicy.isEnabled(modelId: other, environment: [:]), "\(other)")
            #expect(Qwen4SupportPolicy.contextLimit(modelID: other, environment: [:]) == nil)
        }
    }

    /// Owner decision: the native context, no cap. Before a configuration is
    /// loaded the listing quotes the build's declared window; a loaded native
    /// configuration and the operator's lower limit still decide.
    @Test(arguments: qualified)
    func contextIsTheNativeWindow(id: String) async throws {
        let key = Qwen4SupportPolicy.contextEnvironmentKey
        #expect(Qwen4SupportPolicy.contextLimit(modelID: id, environment: [:]) == 1_048_576)
        #expect(Qwen4SupportPolicy.contextLimit(modelID: id, modelType: "qwen4_moe",
            nativeContextTokens: 1_048_576, environment: [:]) == 1_048_576)
        #expect(Qwen4SupportPolicy.contextLimit(modelID: id, environment: [key: "262144"]) == 262_144)
        #expect(Qwen4SupportPolicy.contextLimit(modelID: id, environment: [key: "2000000"]) == 1_048_576)
        // Flash-Next keeps its own window.
        #expect(Qwen4SupportPolicy.contextLimit(
            modelID: Qwen4SupportPolicy.registryModelID, environment: [:]) == 262_144)

        let engine = MultiModelBatchSchedulerEngine(
            acquire: { id in throw MultiModelBatchSchedulerEngineError.modelNotLoaded(id) },
            tokenizerProvider: { _ in throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization },
            availableModels: { [id] })
        #expect(try await engine.availableModels().first?.contextLength == 1_048_576)
    }

    /// Required and named tool choices keep the trained template and frame the
    /// call in the sampler, as Flash-Next's do, only for the qualified ID with
    /// the A3B's own full-checkpoint type; inner reasoning spans stay reasoning.
    @Test(arguments: qualified)
    func nativeToolFramingNeedsTheIDAndItsOwnType(id: String) throws {
        var input = OpenAIChatCompletionRequest(model: id,
            messages: [.init(role: .user, content: .text("Copy literal <think>data</think> exactly."))],
            tools: ["first", "second"].map { OpenAITool(function: .init(name: $0)) }, toolChoice: .mode(.required))
        let native = try ToolChoicePromptPolicy.prepare(input, modelType: "qwen4_moe")
        let legacy = try ToolChoicePromptPolicy.prepare(input)
        #expect(native.messages == input.messages)
        #expect(native.messages != legacy.messages)
        #expect(native.requiresToolCall)
        for type in ["qwen4_moe_text", "qwen4_exp"] {
            #expect(try ToolChoicePromptPolicy.prepare(input, modelType: type).messages == legacy.messages)
        }
        input.model = "other/qwen4-moe"
        #expect(try ToolChoicePromptPolicy.prepare(input, modelType: "qwen4_moe").messages
            == ToolChoicePromptPolicy.prepare(input).messages)

        #expect(ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(.init(modelId: id, modelType: "qwen4_moe")))
        #expect(!ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(.init(modelId: id, modelType: "qwen4_exp")))
        #expect(ToolChoiceEnforcementPolicy.nativeStructuredTarget(.init(modelId: id, modelType: "qwen4_moe")))
    }

    /// Omitted sampling knobs take the checkpoint's `generation_config.json`
    /// (the card's thinking-mode values: temperature 1.0, top-p 0.95, top-k
    /// 20, no presence penalty), so MTP rows keep speculating. Explicit values win.
    @Test(arguments: qualified)
    func samplingDefaultsComeFromTheCheckpoint(id: String) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen4-moe-sampling-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"""
            {"bos_token_id":248044,"do_sample":true,"eos_token_id":[248046,248044],"pad_token_id":248044,
             "temperature":1.0,"top_k":20,"top_p":0.95}
            """#.utf8).write(to: directory.appendingPathComponent("generation_config.json"))
        #expect(EngineV2SamplingDefaults.honorsArtifactDefaults(modelId: id, modelType: "qwen4_moe"))
        let defaults = EngineV2SamplingDefaults.resolve(modelId: id, modelType: "qwen4_moe",
            modelDirectory: directory, environment: [:])
        #expect(defaults == EngineV2SamplingDefaults(temperature: 1.0, topP: 0.95, topK: 20))
        #expect(defaults.presencePenalty == nil)
        for type in ["qwen4_moe_text", "qwen4_exp", nil] as [String?] {
            #expect(!EngineV2SamplingDefaults.honorsArtifactDefaults(modelId: id, modelType: type))
        }
        #expect(!EngineV2SamplingDefaults.honorsArtifactDefaults(modelId: "other/a3b", modelType: "qwen4_moe"))
    }
}
