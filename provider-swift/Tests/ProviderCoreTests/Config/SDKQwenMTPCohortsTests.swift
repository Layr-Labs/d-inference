import Testing
@testable import ProviderCore

/// `DARKBLOOM_QWEN_MTP_MAX_BATCH` and its three cohort rollbacks (SDK-read):
/// the LaunchAgent forwards the operator's value, and the provider sets no
/// default of its own, so one Qwen row speculates, as before.
@Suite("SDK Qwen MTP cohorts")
struct SDKQwenMTPCohortsTests {
    static let keys = [
        "DARKBLOOM_QWEN_MTP_MAX_BATCH", "DARKBLOOM_QWEN_MTP_ROW_WIDTHS",
        "DARKBLOOM_QWEN_MTP_COHORT_DRAFTS", "DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN",
        "DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION",
    ]

    @Test func eachKeyReachesTheInstalledService() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["2", "0"] {
                #expect(LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value, "\(key)")
            }
        }
    }

    @Test func theProviderSetsNoDefault() {
        for key in Self.keys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
        }
    }
}
