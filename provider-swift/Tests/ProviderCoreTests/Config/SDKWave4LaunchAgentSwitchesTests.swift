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
        "DARKBLOOM_CBV2_PAGED_ROWS_SDPA_PARTITION",
        "DARKBLOOM_QWEN4_QSA_DECODE_QK_DC32",
        "DARKBLOOM_QWEN4_QSA_INDEXER_NAX_SKIP_MASKED",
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

    @Test func emptyMasterVetoesDiagnostics() {
        let master = "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY"
        var environment = [master: "", "DARKBLOOM_GEMMA4_CB_OPS": "400"]
        for key in SDKGemmaCommandBufferOperationsTests.diagnostics { environment[key] = "1" }
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
            logPath: "/test/provider.log", environment: environment)
        let service = plist["EnvironmentVariables"] as? [String: String] ?? [:]
        for (key, value) in environment { #expect(service[key] == value, "\(key)") }
    }

    @Test func theProviderSetsNoDefault() {
        let controls = ["PREFIX_CHECKPOINT_GENERATED", "PREFIX_CHECKPOINT_STRIDE", "QWEN4_PREFILL_GATHER_VIEWS",
            "CBV2_RETAIN_CACHED_PREFIX", "QWEN4_RETAIN_SEGMENT_MIB", "QWEN4_QSA_GATHER_V2",
            "QWEN4_MTP_RESTORE_HOST", "QWEN4_LAYER_ASYNC",
            "GEMMA4_MTP_RECT_VERIFY", "GEMMA4_CB_OPS", "GEMMA4_IDLE_WAKE",
            "GEMMA4_PARALLEL_ARGMAX", "GEMMA4_RECT_ATTENTION", "QWEN_MTP_BATCHED_ATTENTION", "CBV2_PAGED_ROWS_SDPA",
            "QWEN4_QSA_DECODE_QK", "QWEN4_QSA_INDEXER_NAX", "QWEN4_NEAR_END_CHECKPOINT",
            "CBV2_FINISHING_PROMPT_LANE_ON_GRID"].map { "DARKBLOOM_" + $0 }
        for key in Self.keys + controls {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
            for chip in ["Apple M4 Max", "Apple M5 Max", "Apple M5 Ultra"] {
                let maxGather = chip == "Apple M5 Max" && key == "DARKBLOOM_QWEN4_QSA_GATHER_V2"
                #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip).contains(key) == maxGather, "\(key)")
            }
            let rollback = key == "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE" ? "all" : "0"
            for value: String? in [nil, "", rollback] {
                var environment = [String: String]()
                environment[key] = value
                let plist = LaunchAgent.makeServicePlist(
                    label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                    logPath: "/test/provider.log", environment: environment)
                let service = plist["EnvironmentVariables"] as? [String: String] ?? [:]
                #expect((service[key] ?? "") == (value ?? ""), "\(key)")
                #expect(SDKFeatureDefaults.plan(environment: environment).set[key] == nil, "\(key)")
            }
        }
    }

    @Test func installedServicePreservesForegroundOverridesAndProfileEligibility() {
        let keys = Self.keys + [EngineV2Factory.qwen4NearEndCheckpointKey, "DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION"]
        for value: String? in [nil, "", "0", "false", "no", "off", " OFF ", "1", "yes", "on"] {
            var foreground = [String: String]()
            for key in keys { foreground[key] = value }
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let service = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            for key in keys { #expect(service[key] == foreground[key], "\(key)") }
            #expect(EngineV2Factory.qwen4NearEndCheckpointEnabled(environment: service)
                == EngineV2Factory.qwen4NearEndCheckpointEnabled(environment: foreground))
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(service)
                == ServingPerformanceProfiles.runtimeOverridesAreAbsent(foreground))
        }
    }

    @Test func switchesForwardTheirOffWords() {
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
