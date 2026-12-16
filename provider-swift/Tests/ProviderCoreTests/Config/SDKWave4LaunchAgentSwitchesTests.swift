import Testing
@testable import ProviderCore

/// The wave-4 SDK switches (mlx-swift-lm PRs #612-#618): the LaunchAgent
/// forwards the operator's exact value and the provider sets no default, so an
/// installed service can opt in or roll back each path.
@Suite("Wave-4 SDK switches reach the LaunchAgent")
struct SDKWave4LaunchAgentSwitchesTests {
    static let keys = [
        "DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER",
        "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128",
        "DARKBLOOM_QWEN3VL_FUSED_SDPA_72",
        "DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16",
        "DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D",
        "DARKBLOOM_DEEPSEEK_INDEXER_NAX",
        "DARKBLOOM_RESIDUAL_RMS_NORM_M4",
        "DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_PAGED_MTP_MULTI_QUERY",
    ]

    @Test func eachKeyReachesTheInstalledService() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["1", "0", "off"] {
                #expect(
                    LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value,
                    "\(key)=\(value)")
            }
            #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[key] == nil, "\(key)")
        }
    }

    @Test func theProviderSetsNoDefault() {
        for key in Self.keys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
        }
    }

    @Test func defaultOnSwitchesForwardTheirOffWords() {
        let keys = [
            "DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER",
            "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
            "DARKBLOOM_PAGED_MTP_MULTI_QUERY",
        ]
        for key in keys {
            for value in ["0", "false", "no", "off", "1"] {
                #expect(
                    LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value,
                    "\(key)=\(value)")
            }
        }
    }

    @Test func defaultOffOptInsForwardTheirOnWords() {
        let keys = [
            "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128",
            "DARKBLOOM_QWEN3VL_FUSED_SDPA_72",
            "DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16",
            "DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D",
            "DARKBLOOM_DEEPSEEK_INDEXER_NAX",
            "DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION",
        ]
        for key in keys {
            for value in ["1", "true", "yes", "on", "0"] {
                #expect(
                    LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value,
                    "\(key)=\(value)")
            }
        }
        let m4Key = "DARKBLOOM_RESIDUAL_RMS_NORM_M4"
        #expect(LaunchAgent.passthroughEnvironment(from: [m4Key: "1"], injected: [])[m4Key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [m4Key: "0"], injected: [])[m4Key] == "0")
    }

    @Test func qwen4NAXGeometryOverrideIsForwardedAtExactValues() {
        let key = "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128"
        #expect(!Qwen4KillSwitches.all.contains { $0.key == key })
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
    }
}
