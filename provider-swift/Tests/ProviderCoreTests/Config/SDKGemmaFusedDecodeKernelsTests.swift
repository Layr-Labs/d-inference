import Testing
@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_FUSED_NORMS` and its four component switches (SDK-read):
/// the LaunchAgent forwards the operator's value, and the provider sets no
/// default of its own, so the opt-in stays off.
@Suite("SDK Gemma fused decode kernels")
struct SDKGemmaFusedDecodeKernelsTests {
    static let keys = [
        "DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE",
        "DARKBLOOM_GEMMA4_FUSED_ROUTING", "DARKBLOOM_EXACT_GEGLU", "DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM",
    ]

    @Test func eachKeyReachesTheInstalledService() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["1", "0"] {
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
