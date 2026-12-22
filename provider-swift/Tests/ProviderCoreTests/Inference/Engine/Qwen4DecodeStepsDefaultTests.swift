// Copyright © 2026 Eigen Labs.
// Qwen4-35B-A3B holds one decode-only step after each prompt chunk while
// other requests decode (`EngineV2Factory.qwen4DecodeStepsBetweenChunks`);
// Flash-Next keeps a chunk in every step unless the switch is set, and other
// families never read it. Chunk geometry is unchanged.

import Foundation
import MLX
import MLXLLM
import MLXVLM
import Testing

@testable import MLXLMCommon
@testable import ProviderCore

@Suite("Qwen4 decode-only steps between prompt chunks", .serialized)
struct Qwen4DecodeStepsDefaultTests {
    static let key = EngineV2Factory.qwen4DecodeStepsKey
    static let a3bTypes = ["qwen4_moe", "qwen4_moe_text", " QWEN4_MOE_TEXT "]
    static let flashNextTypes = ["qwen4_exp", "qwen4_exp_text"]

    static func steps(_ modelType: String?, _ environment: [String: String] = [:]) -> Int {
        EngineV2Factory.qwen4DecodeStepsBetweenChunks(modelType: modelType, environment: environment)
    }

    @Test func theSwitchIsForwardedToTheInstalledService() {
        #expect(Self.key == "DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        #expect(KillSwitchForwardingTests.allowlisted.contains(Self.key))
        for value in ["0", "off", "8"] {
            #expect(KillSwitchForwardingTests.forwarded(Self.key, value) == value, "\(value)")
        }
    }

    @Test("unset or blank: one for Qwen4-35B-A3B, none for Flash-Next")
    func theDefaultIsA3BOnly() {
        #expect(EngineV2Factory.qwen4DefaultDecodeStepsBetweenChunks == 1)
        #expect(EngineV2Factory.qwen4DecodeStepsDefaultModelTypes == ["qwen4_moe", "qwen4_moe_text"])
        for environment in [[:], [Self.key: ""], [Self.key: "  "]] {
            for type in Self.a3bTypes {
                #expect(Self.steps(type, environment) == 1, "\(type) \(environment)")
            }
            for type in Self.flashNextTypes {
                #expect(Self.steps(type, environment) == 0, "\(type) \(environment)")
            }
        }
    }

    @Test("0 to 64 sets every Qwen4 type, an on word the default, anything else rolls back")
    func explicitValues() {
        let cases: [(String, Int)] = [
            ("0", 0), ("1", 1), ("2", 2), (" 8 ", 8), ("64", 64), ("65", 0), ("-1", 0),
            ("on", 1), ("TRUE", 1), ("yes", 1),
            ("off", 0), ("false", 0), ("no", 0), ("none", 0), ("four", 0), ("4.0", 0),
        ]
        for type in Self.a3bTypes + Self.flashNextTypes {
            for (raw, expected) in cases {
                #expect(Self.steps(type, [Self.key: raw]) == expected, "\(type)=\(raw)")
            }
        }
    }

    @Test("other models never hold steps for this switch")
    func otherModelsAreUntouched() {
        for type in [nil, "", "qwen3_5_moe", "qwen3_5_moe_text", "gemma4_text", "glm5_next", "qwen4"] as [String?] {
            for environment in [[:], [Self.key: "4"], [Self.key: "on"]] {
                #expect(Self.steps(type, environment) == 0, "\(type ?? "nil") \(environment)")
            }
        }
    }

    // MARK: Loaded targets through the production scheduler config

    /// A tiny native Qwen4 text configuration (no PLE layers), as
    /// `Qwen4PagingPrefixIntegrationTests` builds it.
    static func tinyText(modelType: String) -> Qwen4ExpTextConfiguration {
        var text = Qwen4ExpTextConfiguration()
        text.modelType = modelType
        text.hiddenSize = 64
        text.hiddenLayers = 2
        text.attentionHeads = 2
        text.kvHeads = 1
        text.headDim = 64
        text.linearNumValueHeads = 2
        text.linearNumKeyHeads = 1
        text.linearKeyHeadDim = 64
        text.linearValueHeadDim = 64
        text.vocabularySize = 64
        text.maxPositionEmbeddings = 512
        text.fullAttentionInterval = 2
        text.layerTypes = ["linear_attention", "qwen_sparse_attention"]
        text.hcCount = 2
        text.hcLowrank = 8
        text.pleLayerIds = []
        text.pleEmbedDim = 64
        text.indexerNHeads = 2
        text.indexerKVHeads = 1
        text.indexerHeadDim = 32
        text.indexerBudget = 16
        text.indexerCompressRatio = 4
        text.numExperts = 1
        text.numExpertsPerTok = 1
        text.sharedExpertIntermediateSize = 32
        text.moeIntermediateSize = 32
        text.mropeSection = [2, 1, 1]
        return text
    }

    /// The three classes a native Qwen4 checkpoint loads as. Their random
    /// weights are evaluated, as a loaded model's are, so no unevaluated draw
    /// lengthens the process-global random key chain for later tests.
    static func loadedTargets(textType: String, topLevelType: String) -> [(String, any LanguageModel)] {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        var configuration = Qwen4ExpConfiguration(textConfig: tinyText(modelType: textType))
        configuration.modelType = topLevelType
        let text = Qwen4ExpTextModel(tinyText(modelType: textType))
        let full = Qwen4ExpModel(configuration)
        let wrapper = MLXVLM.Qwen4Exp(configuration)
        eval(text, full, wrapper)
        return [("text", text), ("full", full), ("wrapper", wrapper)]
    }

    static func scheduler(_ model: any LanguageModel, _ environment: [String: String] = [:])
        -> CBv2SchedulerConfig
    {
        EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 8, model: model, environment: environment)
    }

    @Test("a loaded Qwen4-35B-A3B holds one step; 0 restores a chunk in every step, geometry unchanged")
    func loadedA3B() {
        for (label, model) in Self.loadedTargets(textType: "qwen4_moe_text", topLevelType: "qwen4_moe") {
            #expect(EngineV2Factory.qwen4ModelType(model) == "qwen4_moe_text", "\(label)")
            let held = Self.scheduler(model)
            let rolledBack = Self.scheduler(model, [Self.key: "0"])
            #expect(held.decodeStepsBetweenPrefillChunks == 1, "\(label)")
            #expect(rolledBack.decodeStepsBetweenPrefillChunks == 0, "\(label)")
            #expect(Self.scheduler(model, [Self.key: "8"]).decodeStepsBetweenPrefillChunks == 8, "\(label)")
            // Only the interleave differs.
            #expect(held.prefillChunkSize == 512, "\(label)")
            #expect(held.soloPrefillStripeTokens == EngineV2Factory.defaultQwen4MoESoloPrefillStripeTokens, "\(label)")
            #expect(held.maxBatchedTokensPerStep == EngineV2Factory.defaultQwen4MoESoloPrefillStripeTokens, "\(label)")
            #expect(held.prefillChunkSize == rolledBack.prefillChunkSize, "\(label)")
            #expect(held.maxBatchedTokensPerStep == rolledBack.maxBatchedTokensPerStep, "\(label)")
            #expect(held.soloPrefillStripeTokens == rolledBack.soloPrefillStripeTokens, "\(label)")
            #expect(held.mixedStepPrefillTokenCap == rolledBack.mixedStepPrefillTokenCap, "\(label)")
            #expect(held.maxConcurrentRequests == rolledBack.maxConcurrentRequests, "\(label)")
            #expect(held.maxConcurrentPartialPrefills == rolledBack.maxConcurrentPartialPrefills, "\(label)")
        }
    }

    @Test("a loaded Flash-Next holds none unless the switch is set")
    func loadedFlashNext() {
        for (label, model) in Self.loadedTargets(textType: "qwen4_exp_text", topLevelType: "qwen4_exp") {
            #expect(EngineV2Factory.qwen4ModelType(model) == "qwen4_exp_text", "\(label)")
            let config = Self.scheduler(model)
            #expect(config.decodeStepsBetweenPrefillChunks == 0, "\(label)")
            #expect(config.soloPrefillStripeTokens == EngineV2Factory.defaultSoloPrefillStripeTokens, "\(label)")
            #expect(config.maxBatchedTokensPerStep == CBv2SchedulerConfig().maxBatchedTokensPerStep, "\(label)")
            #expect(Self.scheduler(model, [Self.key: "on"]).decodeStepsBetweenPrefillChunks == 1, "\(label)")
            #expect(Self.scheduler(model, [Self.key: "3"]).decodeStepsBetweenPrefillChunks == 3, "\(label)")
        }
    }
}
