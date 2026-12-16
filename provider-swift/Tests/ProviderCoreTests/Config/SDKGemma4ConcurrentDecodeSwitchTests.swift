import Testing
@testable import ProviderCore

/// T3-CB's Gemma 4 CBv2 concurrent-decode switches (SDK-read, once per
/// process, all default off): the LaunchAgent forwards the operator's value at
/// its value, the provider invents no default, and any GEMMA runtime override
/// disqualifies a reviewed serving profile.
@Suite("SDK Gemma 4 concurrent decode switches")
struct SDKGemma4ConcurrentDecodeSwitchTests {
    static let keys = [
        "DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE",
        "DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS",
        "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
        "DARKBLOOM_GEMMA4_IDLE_WAKE",
        "DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE",
        "DARKBLOOM_CBV2_STEP_HOTPATH",
    ]

    @Test func everySwitchReachesTheInstalledService() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["1", "0", "on", "off"] {
                #expect(
                    LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key]
                        == value, "\(key)=\(value)")
            }
        }
    }

    @Test func theProviderSetsNoDefault() {
        for key in Self.keys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
        }
    }

    @Test func gemmaRuntimeOverridesDisqualifyReviewedProfiles() {
        for key in Self.keys {
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]), "\(key)")
        }
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD": "0"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_GEMMA_MTP_LONE_ROW": "0"]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_PREFIX_CACHE": "0"]))
    }
}
