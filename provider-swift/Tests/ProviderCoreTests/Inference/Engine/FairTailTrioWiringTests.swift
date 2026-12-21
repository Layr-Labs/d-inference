import MLXLLM
import MLXLMCommon
import Testing

@testable import ProviderCore

struct FairTailTrioWiringTests {
    @Test func requiresExplicitProductionA3BAndThreeSlots() {
        var text = Qwen4ExpTextConfiguration()
        text.modelType = "qwen4_moe_text"
        text.hiddenLayers = 40
        text.hiddenSize = 2048
        text.attentionHeads = 16
        text.kvHeads = 2
        text.headDim = 256
        text.numExperts = 256
        text.numExpertsPerTok = 8
        text.moeIntermediateSize = 512
        text.sharedExpertIntermediateSize = 512
        text.vocabularySize = 248_320
        text.tieWordEmbeddings = false
        text.mtpNumHiddenLayers = 1
        let ultra: (family: ChipFamily, tier: ChipTier) = (.m5, .ultra)
        let trio = EngineV2Factory.fairTailTrioKey
        let progress = EngineV2Factory.fairTailProgressKey
        let layers = EngineV2Factory.fairShareLayerKey
        let environment = [
            trio: "1", layers: "1",
            CBv2FairShareDecodePolicy.switchKey: "1",
            CBv2FairShareDecodePolicy.targetRoundUsKey: "7240",
            "DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_PREFIX_CACHE_MEMORY": "0",
            EngineV2Factory.maxPartialPrefillsKey: "3",
            EngineV2Factory.stepTokenBudgetKey: "6208",
            EngineV2Factory.soloPrefillStripeKey: "2048",
        ]
        // Resolve real provider geometry without constructing a model or running inference.
        var config = EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 3, model: nil, chipIdentity: ultra, environment: environment)
        #expect(!config.joinFairShareTails)
        #expect(!config.fairTailProgress)
        #expect(config.maxBatchedTokensPerStep == 6208)
        #expect(config.maxConcurrentPartialPrefills == 3)
        #expect(config.soloPrefillStripeTokens == 2048)
        config.multiDecodeHoldCap = nil
        config.prefillHoldWaitersCap = nil
        config.finishingPromptsClaimUnderFixedGrid = false
        config.fairShareDecodePolicy = EngineV2Factory.fairShareDecodePolicy(
            modelType: text.modelType, chipIdentity: ultra, environment: environment)
        #expect(config.fairShareDecodePolicy?.targetRoundUs == 7240)

        func resolved(
            _ values: [String: String],
            chip: (family: ChipFamily, tier: ChipTier)? = (.m5, .ultra),
            adjust: (inout CBv2SchedulerConfig) -> Void = { _ in }
        ) -> CBv2SchedulerConfig {
            var candidate = config
            adjust(&candidate)
            EngineV2Factory.configureFairTails(
                text, chip: chip, config: &candidate, environment: values)
            return candidate
        }
        #expect(resolved(environment).joinFairShareTails)
        #expect(!resolved(environment).fairTailProgress)
        var on = environment
        on[progress] = "1"
        #expect(resolved(on).joinFairShareTails)
        #expect(resolved(on).fairTailProgress)
        var service = on
        service[EngineV2Factory.qwen4A3BStripeKey] = service.removeValue(forKey: EngineV2Factory.soloPrefillStripeKey)
        let installed = LaunchAgent.passthroughEnvironment(from: service, injected: [])
        #expect(installed == service)
        #expect(resolved(installed).fairTailProgress)
        #expect(!resolved(on, chip: (.m5, .max)).joinFairShareTails)
        #expect(!resolved(on, chip: (.m3, .ultra)).fairTailProgress)
        #expect(!resolved(on, chip: nil).joinFairShareTails)

        for key in environment.keys where key != EngineV2Factory.soloPrefillStripeKey {
            var missing = on
            missing[key] = nil
            let result = resolved(missing)
            #expect(!result.joinFairShareTails && !result.fairTailProgress, "\(key)")
        }
        for raw in ["0", "true", " 1", "1 ", "", "1\n", "01", "2"] {
            var invalid = on
            invalid[progress] = raw
            #expect(resolved(invalid).joinFairShareTails)
            #expect(!resolved(invalid).fairTailProgress)
            for key in [trio, layers, CBv2FairShareDecodePolicy.switchKey] {
                invalid = on
                invalid[key] = raw
                let result = resolved(invalid)
                #expect(!result.joinFairShareTails && !result.fairTailProgress)
            }
        }
        var ignored = on
        ignored["DARKBLOOM_QWEN4_FAIR_TAIL_PAID"] = "1"
        #expect(resolved(ignored).fairTailProgress)
        ignored[trio] = nil
        #expect(!resolved(ignored).joinFairShareTails)
        #expect(!resolved(ignored).fairTailProgress)

        for (key, value) in [
            ("DARKBLOOM_QWEN4_COLD_GRID_JOIN", "1"),
            ("DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS", "1"),
            ("DARKBLOOM_PREFIX_CACHE", "1"), ("DARKBLOOM_PREFIX_CACHE_MEMORY", "1"),
            (EngineV2Factory.stepTokenBudgetKey, "6209"),
            (EngineV2Factory.maxPartialPrefillsKey, "2"),
            (CBv2FairShareDecodePolicy.targetRoundUsKey, "invalid"),
            (CBv2FairShareDecodePolicy.minTokensKey, "2"),
            (CBv2FairShareDecodePolicy.assumedDepthKey, "2"),
        ] {
            var other = on
            other[key] = value
            #expect(!resolved(other).joinFairShareTails, "\(key)")
        }
        for key in ["DARKBLOOM_QWEN4_MULTIROW", "DARKBLOOM_QWEN4_BATCHED_QSA",
                    "DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL"] {
            var other = on
            for raw in ["0", "off", "1 ", "no", "true", ""] {
                other[key] = raw
                #expect(!resolved(other).joinFairShareTails)
            }
            other[key] = "1"
            #expect(resolved(other).joinFairShareTails)
        }

        let exclusions: [(inout CBv2SchedulerConfig) -> Void] = [
            { $0.fairShareDecodePolicy = nil }, { $0.decodePriorityEnabled = true },
            { $0.alignThreePromptFinishes = true }, { $0.prefillDecodeBudget = 6144 },
            { $0.prefillDecodeMaxRows = 1 }, { $0.maxPrefillRowsPerStep = 1 },
            { $0.multiDecodeHoldCap = 0 }, { $0.prefillHoldWaitersCap = 0 },
            { $0.finishingPromptsClaimUnderFixedGrid = true }, { $0.prefillSliceLayers = 1 },
            { $0.enablePrefixCache = true }, { $0.soloPrefillStripeTokens = nil },
            { $0.soloPrefillStripeTokens = 4096 }, { $0.maxConcurrentRequests = 2 },
            { $0.maxConcurrentPartialPrefills = 2 }, { $0.maxBatchedTokensPerStep = 6207 },
            { $0.maxBatchedTokensPerStep = 6209 },
        ]
        for (index, adjust) in exclusions.enumerated() {
            let result = resolved(on, adjust: adjust)
            #expect(!result.joinFairShareTails && !result.fairTailProgress, "case \(index)")
        }
        text.mtpNumHiddenLayers = 0
        #expect(!resolved(on).joinFairShareTails)
        text.mtpNumHiddenLayers = 1
        text.indexerCompressRatio = 8
        #expect(!resolved(on).joinFairShareTails)
        text.indexerCompressRatio = 4
        text.modelType = "qwen4_exp_text"
        #expect(!resolved(on).joinFairShareTails)
        text.modelType = "qwen4_moe"
        #expect(resolved(on).joinFairShareTails)
    }
}
