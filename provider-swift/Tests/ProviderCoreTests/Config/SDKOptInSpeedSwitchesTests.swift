import Testing
@testable import ProviderCore

/// The SDK's opt-in speed switches (top-k-first sampling, the finishing-prompt
/// lane, Inkling 2 DSpark row blocks): the LaunchAgent forwards each. The
/// provider turns the finishing-prompt lane on by default (measured: a short
/// prompt's first token behind a long prefill -81 %) and leaves the other two
/// off (no measured gain).
@Suite("SDK opt-in speed switches")
struct SDKOptInSpeedSwitchesTests {
    static let lane = "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE"
    static let offKeys = ["DARKBLOOM_CBV2_TOPK_FIRST", "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS"]

    @Test func everySwitchReachesTheInstalledService() {
        for key in Self.offKeys + [Self.lane] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [])[key] == "1", "\(key)")
        }
    }

    @Test func theProviderLeavesTopKFirstAndRowBlocksOff() {
        let plan = SDKFeatureDefaults.plan(environment: [:])
        for key in Self.offKeys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(plan.set[key] == nil, "\(key)")
        }
    }

    @Test func theFinishingPromptLaneIsOnByDefault() {
        let key = Self.lane
        #expect(SDKFeatureDefaults.onByDefault.contains(key))
        #expect(SDKFeatureDefaults.injectableKeys.contains(key))
        // Unset or empty: the release's default, the SDK's on word.
        #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == "1")
        #expect(SDKFeatureDefaults.plan(environment: [key: ""]).set[key] == "1")
        // The operator's value wins: `0` is the kill switch.
        #expect(SDKFeatureDefaults.plan(environment: [key: "0"]).set[key] == nil)
        // The release's value is never written into a service plist; the
        // operator's `0` is.
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [key])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], injected: [])[key] == "0")
    }
}
