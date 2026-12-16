import Testing
@testable import ProviderCore

/// T3-CB's Gemma 4 CBv2 concurrent-decode switches (SDK-read, once per
/// process, all default off): the LaunchAgent forwards the operator's value at
/// its value through the default injected set and the service plist, the
/// provider invents no default, and Gemma switches use the Qwen4 kill-switch
/// classification for reviewed serving profiles.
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
    static let forwardedCrossBranchKeys = [
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE",
        "DARKBLOOM_CERTIFIED_TOKENS",
        "DARKBLOOM_GEMMA4_NAX_GROUP32",
    ]
    static let allForwardedKeys = keys + forwardedCrossBranchKeys

    @Test func everySwitchReachesTheInstalledService() {
        for key in Self.allForwardedKeys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["1", "0", "on", "off"] {
                #expect(
                    LaunchAgent.passthroughEnvironment(from: [key: value])[key] == value,
                    "\(key)=\(value)")
            }
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label,
                programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
                logPath: "/tmp/darkbloom-t3cb-test.log",
                environment: [key: "1"])
            let environment = plist["EnvironmentVariables"] as? [String: String]
            #expect(environment?[key] == "1", "\(key) plist")
        }
    }

    @Test func certifiedHeadForceFallbackStaysOutOfTheService() throws {
        let testOnly = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK"
        let subSwitches = [
            "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW": "on",
            "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE": "true",
        ]
        #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(testOnly))
        #expect(LaunchAgent.passthroughEnvironment(from: [testOnly: "1"])[testOnly] == nil)
        #expect(!Gemma4KillSwitches.all.contains { $0.key == testOnly })
        var requested = [testOnly: "1", "DARKBLOOM_GEMMA4_CERTIFIED_HEAD": "1"]
        for (key, value) in subSwitches {
            requested[key] = value
            #expect(Gemma4KillSwitches.byKey[key]?.restore == .offWord, "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: ""])[key] == nil, "\(key)=empty")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key) default")
        }
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label,
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/darkbloom-t3cb.log",
            environment: requested)
        let environment = try #require(plist["EnvironmentVariables"] as? [String: String])
        #expect(environment[testOnly] == nil)
        #expect(environment["DARKBLOOM_GEMMA4_CERTIFIED_HEAD"] == "1")
        for (key, value) in subSwitches {
            #expect(environment[key] == value, "\(key) plist")
            let emptyPlist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label,
                programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
                logPath: "/tmp/darkbloom-t3cb.log",
                environment: [key: ""])
            let emptyEnvironment = emptyPlist["EnvironmentVariables"] as? [String: String]
            #expect(emptyEnvironment?[key] == nil, "\(key)=empty plist")
        }
    }

    @Test func theProviderSetsNoDefault() {
        let m5Ultra = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.m5UltraOnly, environment: [:])
        for key in Self.allForwardedKeys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(!SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            #expect(!SDKFeatureDefaults.m5UltraOnly.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
            #expect(m5Ultra.set[key] == nil, "\(key)")
        }
    }

    @Test func sdkInjectedDefaultsAreNotOperatorOverrides() {
        let m5Ultra = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.m5UltraOnly, environment: [:])
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(m5Ultra.set))
        let forwarded = LaunchAgent.passthroughEnvironment(from: m5Ultra.set)
        #expect(forwarded["DARKBLOOM_GEMMA4_FUSED_NORMS"] == nil)
        #expect(forwarded["DARKBLOOM_GEMMA_LAYER_SUBMIT"] == nil)

        let defaults = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.onByDefault, environment: [:])
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(defaults.set))
        #expect(
            ServingPerformanceProfiles.runtimeOverridesAreAbsent(
                ["DARKBLOOM_GEMMA_SCHEMA_COERCION": "1",
                 "DARKBLOOM_GEMMA_REOPENED_THOUGHTS": "1"]))
    }

    @Test func gemmaSwitchesKeepOrDropReviewedProfilesByClass() {
        for key in Self.keys {
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]), "\(key)=0")
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "off"]), "\(key)=off")
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]), "\(key)=1")
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "on"]), "\(key)=on")
        }
        for key in ["DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD", "DARKBLOOM_GEMMA_MTP_LONE_ROW",
                    "DARKBLOOM_GEMMA4_NAX_ROW_MAP", "DARKBLOOM_GEMMA_MTP_TWO_DRAFTS",
                    "DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS",
                    "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED"] {
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]), "\(key)=0")
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]), "\(key)=1")
        }
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(["DARKBLOOM_GEMMA4_CB_OPS": "100"]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(["DARKBLOOM_GEMMA4_NAX_ROW_MAP": ""]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(["DARKBLOOM_GEMMA_MTP_LONE_ROW": "off"]))

        // On values and geometry/capacity switches drop the profile.
        for key in ["DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA4_NAX_GROUP32",
                    "DARKBLOOM_GEMMA_LAYER_SUBMIT", "DARKBLOOM_GEMMA4_MTP_COUPLED",
                    "DARKBLOOM_GEMMA4_CERTIFIED_HEAD",
                    "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
                    "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE"] {
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]), "\(key)=0")
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]), "\(key)=1")
        }
        for key in ["DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
                    "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE"] {
            for value in ["0", "off", "false", "no", " OFF "] {
                #expect(
                    ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]),
                    "\(key)=\(value)")
            }
            for value in ["1", "on", "true", "yes", "2"] {
                #expect(
                    !ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]),
                    "\(key)=\(value)")
            }
        }
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([
            "DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT": "1"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([
            "DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS": "4"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([
            "DARKBLOOM_GEMMA4_FUTURE_TUNING": "0"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([
            "DARKBLOOM_CBV2_FUTURE_TUNING": "0"]))

        // Provider-side parser switches and injected defaults keep the profile.
        for env in [["DARKBLOOM_GEMMA_SCHEMA_COERCION": "0"],
                    ["DARKBLOOM_GEMMA_SCHEMA_COERCION": "1"],
                    ["DARKBLOOM_GEMMA_REOPENED_THOUGHTS": "0"],
                    ["DARKBLOOM_GEMMA_REOPENED_THOUGHTS": "1"],
                    ["DARKBLOOM_GEMMA4_NATIVE_ENCODER": "off"],
                    ["DARKBLOOM_GEMMA4_NATIVE_ENCODER": "shadow"],
                    ["DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL": "18"],
                    ["DARKBLOOM_CERTIFIED_TOKENS": "1"],
                    ["DARKBLOOM_CERTIFIED_TOKENS": "on"],
                    ["DARKBLOOM_PREFIX_CACHE": "0"]] {
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(env), "\(env)")
        }
        for env in [["DARKBLOOM_CERTIFIED_TOKENS": "0"],
                    ["DARKBLOOM_CERTIFIED_TOKENS": "off"],
                    ["DARKBLOOM_GEMMA4_NATIVE_ENCODER": "on"]] {
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(env), "\(env)")
        }
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
    }
}
