import MLXLLM
import MLXLMCommon
import Testing

@testable import ProviderCore

@Suite("Qwen4 prompt finish policy")
struct Qwen4ThreePromptFinishTests {
    @Test func requiresNativeGeometry() {
        var text = Qwen4ExpTextConfiguration()
        text.modelType = "qwen4_moe_text"
        text.hiddenSize = 2048
        text.hiddenLayers = 40
        text.numExperts = 256
        text.numExpertsPerTok = 8
        text.moeIntermediateSize = 512
        text.sharedExpertIntermediateSize = 512
        #expect(EngineV2Factory.supportsThreePromptFinishes(text))
        let fields: [WritableKeyPath<Qwen4ExpTextConfiguration, Int>] = [
            \Qwen4ExpTextConfiguration.hiddenSize, \.hiddenLayers, \.numExperts,
            \.numExpertsPerTok, \.moeIntermediateSize, \.sharedExpertIntermediateSize,
        ]
        for field in fields {
            var variant = text
            variant[keyPath: field] += 1
            #expect(!EngineV2Factory.supportsThreePromptFinishes(variant))
        }
        for type in ["qwen4_exp_text", "qwen3_5_moe", "qwen4_moe_text_extra", ""] {
            text.modelType = type
            #expect(!EngineV2Factory.supportsThreePromptFinishes(text))
        }
    }

    @Test func threePartialPrefillsKeepDeadlineProjectionDisabled() {
        let key = EngineV2Factory.alignThreePromptFinishesKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!CBv2SchedulerConfig().alignThreePromptFinishes)
        let bound = EngineV2Factory.prefillMaxDeferralsKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(bound))
        #expect(!CBv2SchedulerConfig().allowSecondPromptDeferral)
        #expect(!EngineV2Factory.allowsSecondPromptDeferral([bound: "2"]))
        #expect(!EngineV2Factory.allowsSecondPromptDeferral([key: "1"]))
        for value in ["", "0", "1", "2", "02", "3", "2 ", "true"] {
            let actual = EngineV2Factory.allowsSecondPromptDeferral([key: "1", bound: value])
            #expect(actual == (value == "2"))
        }
        let environment = [
            key: "1", bound: "2", EngineV2Factory.maxPartialPrefillsKey: "3",
            EngineV2Factory.stepTokenBudgetKey: "6208",
        ]
        #expect(!EngineV2Factory.prefillDeadlineProjectionSupported(environment: environment))
        let config = EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 3, model: nil, chipIdentity: nil, environment: environment)
        #expect(!config.alignThreePromptFinishes)
        #expect(!config.allowSecondPromptDeferral)
        #expect(config.maxConcurrentPartialPrefills == 3)
        #expect(config.maxBatchedTokensPerStep == 6208)
    }
}
