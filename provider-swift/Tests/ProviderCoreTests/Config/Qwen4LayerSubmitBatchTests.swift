// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

@Suite("Qwen4 layer submit batching switch")
struct Qwen4LayerSubmitBatchTests {
    @Test func launchAgentForwardsTheSwitch() {
        let key = "DARKBLOOM_QWEN4_LAYER_SUBMIT_BATCH"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "4"])[key] == "4")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test func settingTheSwitchDropsAReviewedServingProfile() {
        let key = "DARKBLOOM_QWEN4_LAYER_SUBMIT_BATCH"
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
    }
}
