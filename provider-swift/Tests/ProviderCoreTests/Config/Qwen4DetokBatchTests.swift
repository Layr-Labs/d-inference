// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

@Suite("Qwen4 batched detokenization switch")
struct Qwen4DetokBatchTests {
    @Test func optInRequiresAQwen4A3BTargetAndAnOnWord() {
        let key = Qwen4DetokBatch.environmentKey
        for modelType in ["qwen4_moe", "qwen4_moe_text", "Qwen4_MoE_Text "] {
            #expect(Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: "1"]))
            for value in ["on", "true", " TRUE ", "yes", "Yes"] {
                #expect(
                    Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: value]),
                    "\(modelType) \(value)")
            }
            for value in ["0", "off", "false", "no", "", "2", "stages"] {
                #expect(
                    !Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: value]),
                    "\(modelType) \(value)")
            }
            #expect(!Qwen4DetokBatch.enabled(modelType: modelType, environment: [:]))
        }
    }

    @Test func flashNextAndOtherModelFamiliesNeverTakeIt() {
        let key = Qwen4DetokBatch.environmentKey
        for modelType in [
            "qwen4_exp", "qwen4_exp_text", "qwen35", "qwen4_moe_vl", "",
            "qwen4_moe_text_extra", "qwen4_moe_extra",
        ] {
            for value in ["1", "true", "yes", "on"] {
                #expect(
                    !Qwen4DetokBatch.enabled(modelType: modelType, environment: [key: value]),
                    "\(modelType) \(value)")
            }
        }
        #expect(!Qwen4DetokBatch.enabled(modelType: nil, environment: [key: "1"]))
    }

    @Test func launchAgentForwardsTheSwitch() {
        let key = Qwen4DetokBatch.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test func overridingTheSwitchDropsTheReviewedServingProfile() {
        let key = Qwen4DetokBatch.environmentKey
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
        for value in ["1", "0", "off", "on"] {
            #expect(
                !ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]), "\(value)")
        }
    }
}
