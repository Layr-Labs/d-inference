import Testing
@testable import ProviderCore

/// The SDK's opt-in speed switches (top-k-first sampling, the finishing-prompt
/// lane, Inkling 2 DSpark row blocks): the LaunchAgent forwards each, and the
/// provider leaves each off until a benchmark measures it on.
@Suite("SDK opt-in speed switches")
struct SDKOptInSpeedSwitchesTests {
    static let keys = [
        "DARKBLOOM_CBV2_TOPK_FIRST", "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE", "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS",
    ]

    @Test func everySwitchReachesTheInstalledService() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [])[key] == "1", "\(key)")
        }
    }

    @Test func theProviderLeavesEachOff() {
        let plan = SDKFeatureDefaults.plan(environment: [:])
        for key in Self.keys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(plan.set[key] == nil, "\(key)")
        }
    }
}
