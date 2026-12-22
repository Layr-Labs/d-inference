import Foundation
@testable import MLXLLM
@testable import MLXLMCommon
@testable import ProviderAppAttest
import Testing

@testable import ProviderCore

/// Tests for the `LaunchAgent` restart error surface. The launchctl
/// kickstart/bootstrap behaviour itself is environment-dependent (it mutates a
/// real launchd domain) and is covered by manual verification; here we pin the
/// pure, deterministic pieces: the new error cases and their messages.
@Suite("LaunchAgent restart errors")
struct LaunchAgentRestartTests {

    @Test("notInstalled explains how to start the provider")
    func notInstalledDescription() {
        let message = LaunchAgentError.notInstalled.description
        #expect(message.contains("not installed"))
        #expect(message.contains("darkbloom start"))
    }

    @Test("kickstartFailed surfaces the underlying detail")
    func kickstartFailedDescription() {
        let message = LaunchAgentError.kickstartFailed("boom").description
        #expect(message.contains("kickstart"))
        #expect(message.contains("boom"))
    }

    // `darkbloom stop` must persistently disable the agent (launchctl disable)
    // in addition to bootout: bootout only affects the current login session,
    // and the plist left on disk (RunAtLoad=true) would otherwise restart the
    // provider at the next reboot/login. If the disable fails, the error must
    // warn the user about exactly that.
    @Test("disableFailed warns the provider may auto-start at next login")
    func disableFailedDescription() {
        let message = LaunchAgentError.disableFailed("boom").description
        #expect(message.contains("disable"))
        #expect(message.contains("auto-start"))
        #expect(message.contains("boom"))
    }

    @Test("watchdog disableFailed warns it may auto-start at next login")
    func watchdogDisableFailedDescription() {
        let message = WatchdogAgentError.disableFailed("boom").description
        #expect(message.contains("disable"))
        #expect(message.contains("auto-start"))
        #expect(message.contains("boom"))
    }
}

@Suite("LaunchAgent environment passthrough")
struct LaunchAgentEnvironmentTests {
    @Test func exactGemmaQuotaSurvivesOnlySingleMacPlistRegeneration() throws {
        let binary = "/test/darkbloom"
        let model = "gemma-4-26b-qat-4bit"
        let key = MixedPrefillPolicy.modelKey
        let entry = "\(model)=1024"
        let service = LaunchAgent.serviceProgramArguments(
            binaryPath: binary, coordinatorURL: "wss://c", models: [model], configPath: nil)
        let local = LaunchAgent.localProgramArguments(
            binaryPath: binary, models: [model], configPath: nil, port: 8080, bind: "127.0.0.1", noAuth: false)
        let member = LaunchAgent.clusterMemberProgramArguments(
            binaryPath: binary, coordinatorURL: "wss://c", configPath: nil)
        func regenerated(_ argv: [String], _ source: [String: String]) throws -> [String: String]? {
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: argv, logPath: "/test/provider.log", environment: source)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            return decoded["EnvironmentVariables"] as? [String: String]
        }

        let source = [key: entry, "UNRELATED_SECRET": "excluded"]
        #expect(LaunchAgent.passthroughEnvironment(from: source).isEmpty)
        for argv in [service, local] {
            let daemon = try #require(try regenerated(argv, source))
            #expect(daemon == [key: entry])
            #expect(MixedPrefillPolicy.resolve(modelID: model, profile: nil, environment: daemon) == 1024)
            #expect(MixedPrefillPolicy.resolve(modelID: "gemma-4-26b", profile: nil, environment: daemon) == nil)
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(daemon))
            #expect(try regenerated(argv, [:]) == nil)
            #expect(try regenerated(argv, ["DARKBLOOM_PREFIX_CACHE": "0"]) == ["DARKBLOOM_PREFIX_CACHE": "0"])
        }
        for argv in [member, service + ["--distributed"], local + ["--distributed=pair"], [binary, "stop"]] {
            #expect(try regenerated(argv, source) == nil)
        }
        for value in ["", "\(model)=0", "\(model)=512", "\(model)=01024", "\(model)=+1024", "other=1024",
                      " \(entry)", "\(entry)\n", "\(entry),", "\(entry),\(entry)", "\(entry),other=512"] {
            #expect(try regenerated(service, [key: value]) == nil)
        }
        let global = MixedPrefillPolicy.globalKey
        let both = [key: entry, global: "256"]
        #expect(MixedPrefillPolicy.resolve(modelID: model, profile: nil, environment: both) == 1024)
        #expect(try regenerated(service, both) == nil)
        #expect(try regenerated(service, [global: "1024"]) == nil)
        #expect(try regenerated(service, [key: entry, global: ""]) == nil)
        #expect(try regenerated(service, [key: entry, SDKFeatureDefaults.injectedMarkerKey: key]) == nil)
    }

    @Test func workerOptInSurvivesDaemonPlistWithoutDiagnosticFlags() throws {
        let key = AppAttestWorkerSelection.qualificationEnvironment
        for value: String? in [nil, "", "0", "true", "yes", " 1 ", "1"] {
            var environment = [
                "DARKBLOOM_NATIVE_APP_ATTEST_QUALIFICATION": "1",
                "DARKBLOOM_NATIVE_SERVE_QUALIFICATION": "1",
                "DARKBLOOM_NATIVE_WORKER_SERVE_QUALIFICATION": "1",
                "UNRELATED_SECRET": "excluded",
            ]
            environment[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: environment)
            let encoded = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let decoded = try #require(try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
            let forwarded = decoded["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(forwarded == (value == "1" ? [key: "1"] : [:]))
            #expect(AppAttestWorkerSelection.enabled(in: forwarded) == (value == "1"))
        }
    }

    @Test func memoryPolicyMatchesForegroundIncludingInvalidAndEmptyValues() {
        let key = SystemMemory.availabilityEnvironmentKey
        for value: String? in [nil, "reclaimable", "free-only", " FREE-ONLY ", "typo", ""] {
            let foreground = value.map { [key: $0] } ?? [:]
            let daemon = LaunchAgent.passthroughEnvironment(from: foreground)
            #expect(SystemMemory.AvailabilityPolicy.resolve(daemon[key])
                == SystemMemory.AvailabilityPolicy.resolve(value))
            if value == nil { #expect(daemon[key] == nil) }
        }
    }

    @Test func forwardsAllowlistedNonEmptyVars() {
        let env = ["DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_PREFIX_CACHE_MEMORY": "1", "PATH": "/usr/bin", "HOME": "/Users/x"]
        let out = LaunchAgent.passthroughEnvironment(from: env)
        // Only the allowlisted opt-out is forwarded to the daemon; PATH/HOME are not.
        #expect(out == ["DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_PREFIX_CACHE_MEMORY": "1"])
    }

    @Test func forwardsModelCDNOverride() {
        let out = LaunchAgent.passthroughEnvironment(from: [
            "DARKBLOOM_R2_CDN_URL": "https://cdn.example.test", "PATH": "/usr/bin",
        ])
        #expect(out == ["DARKBLOOM_R2_CDN_URL": "https://cdn.example.test"])
    }

    @Test(arguments: ["balanced", "k8v4", "k8v8", "native", "malformed"])
    func forwardsIndependentKVPrecisionControls(checkpoint: String) {
        let precision = [
            "DARKBLOOM_CBV2_KV_QUANTIZATION": "k8v8",
            "DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION": checkpoint,
        ]
        let environment = precision.merging(["UNRELATED_SECRET": "excluded"]) { value, _ in value }
        #expect(LaunchAgent.passthroughEnvironment(from: environment) == precision)
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log", environment: environment)
        #expect(plist["EnvironmentVariables"] as? [String: String] == precision)
    }

    @Test func dropsEmptyAndMissingVars() {
        #expect(LaunchAgent.passthroughEnvironment(from: [:]).isEmpty)
        let out = LaunchAgent.passthroughEnvironment(from: [
            "DARKBLOOM_PREFIX_CACHE": "",
            "DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION": "",
            EngineV2Factory.maxPartialPrefillsKey: "",
            PrefillDeadlineMode.environmentKey: "",
            "UNRELATED_SECRET": "excluded",
        ])
        #expect(out.isEmpty)
        #expect(EngineV2Factory.maxConcurrentPartialPrefills(environment: out) == 1)
        #expect(PrefillDeadlineMode.resolve(environment: out) == .enforce)
    }

    @Test func sourceAwareResolutionMatchesForegroundAndLaunchd() {
        let configuredCases: [(name: String, value: PrefillDeadlineMode?)] = [
            ("absent", nil),
            ("enforce", .enforce),
            ("off", .off),
        ]
        let environmentCases: [(name: String, value: String?)] = [
            ("missing", nil),
            ("off", "off"),
            ("enforce", "enforce"),
            ("malformed", "garbage"),
            ("empty", ""),
        ]
        for configuredCase in configuredCases {
            for environmentCase in environmentCases {
                let foreground = environmentCase.value.map {
                    [PrefillDeadlineMode.environmentKey: $0]
                } ?? [:]
                let launchd = LaunchAgent.passthroughEnvironment(from: foreground)
                let expected: PrefillDeadlineMode =
                    configuredCase.value
                    ?? (environmentCase.value == "off" ? .off : .enforce)
                #expect(
                    PrefillDeadlineMode.resolve(
                        configured: configuredCase.value,
                        environment: foreground) == expected,
                    "foreground configured=\(configuredCase.name), env=\(environmentCase.name)")
                #expect(
                    PrefillDeadlineMode.resolve(
                        configured: configuredCase.value,
                        environment: launchd) == expected,
                    "launchd configured=\(configuredCase.name), env=\(environmentCase.name)")
                if environmentCase.name == "empty" {
                    #expect(launchd[PrefillDeadlineMode.environmentKey] == nil)
                }
            }
        }
    }

    @Test func forwardsPrefillOperationalControlsUnchanged() {
        let out = LaunchAgent.passthroughEnvironment(from: [
            EngineV2Factory.maxPartialPrefillsKey: "0",
            PrefillDeadlineMode.environmentKey: "enforce",
            "UNRELATED_SECRET": "excluded",
        ])
        #expect(out == [
            EngineV2Factory.maxPartialPrefillsKey: "0",
            PrefillDeadlineMode.environmentKey: "enforce",
        ])
        #expect(EngineV2Factory.maxConcurrentPartialPrefills(environment: out) == nil)
        #expect(PrefillDeadlineMode.resolve(environment: out) == .enforce)
    }

    @Test func prefillStripePersistsReviewedWidthsAndDropsReviewedProfiles() throws {
        let key = EngineV2Factory.qwen4A3BStripeKey
        let global = EngineV2Factory.soloPrefillStripeKey
        #expect(LaunchAgent.passthroughEnvironment(from: [global: "2048"])[global] == nil)
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for width in ["0", "2048", "4096", "8192"] {
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: [key: width])
            let forwarded = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(forwarded == [key: width])
            for type in ["qwen4_moe", "qwen4_moe_text"] {
                #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(forwarded, modelType: type))
            }
            for type in ["qwen4_exp_text", "qwen3_5_text", "gpt_oss"] {
                #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(forwarded, modelType: type))
            }
        }
        for invalid in ["", "off", "-1", "1", "512", "513", "1024", "16384", String(Int.max),
                        "+2048", "02048", " 2048 ", "2048x", "9223372036854775808"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [key: invalid])[key] == nil, "\(invalid)")
            #expect(EngineV2Factory.qwen4A3BStripeOverride(modelType: "qwen4_moe", environment: [key: invalid]) == nil)
        }
        let chunk = EngineV2Factory.prefillChunkKey
        let shell = [key: "2048", chunk: "2048"]
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        func regenerate(_ environment: [String: String]) throws -> [String: String] {
            let plist = LaunchAgent.makeServicePlist(label: LaunchAgent.label,
                programArguments: ["/test/darkbloom"], logPath: "/test/provider.log", environment: environment)
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: path)
            try LaunchAgent.refreshTerminationAllowance(at: path)
            let saved = try #require(PropertyListSerialization.propertyList(
                from: Data(contentsOf: path), format: nil) as? [String: Any])
            return saved["EnvironmentVariables"] as? [String: String] ?? [:]
        }
        let saved = try regenerate(shell)
        #expect(saved == shell)
        #expect(try regenerate([key: "4096"]) == [key: "4096"])
        #expect(try regenerate([:])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "2048"], injected: [key])[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test func forwardsPrefillGeometryRollbackToProviderJob() {
        // The wide mixed-step chunk is Gemma 4's default; its rollback (and
        // another family's opt-in) only works if it reaches the provider job.
        let rollback = [
            EngineV2Factory.prefillChunkKey: "512",
            EngineV2Factory.stepTokenBudgetKey: "2048",
        ]
        let out = LaunchAgent.passthroughEnvironment(
            from: rollback.merging(["UNRELATED_SECRET": "excluded"]) { value, _ in value })
        #expect(out == rollback)
        // Foreground and launchd resolve the same geometry from the same shell.
        let shell = [EngineV2Factory.prefillChunkKey: "1024", EngineV2Factory.stepTokenBudgetKey: "3072"]
        #expect(EngineV2Factory.prefillGeometry(
            model: nil, environment: LaunchAgent.passthroughEnvironment(from: shell))
            == EngineV2Factory.prefillGeometry(model: nil, environment: shell))
        #expect(EngineV2Factory.prefillGeometry(model: nil, environment: shell).maxBatchedTokensPerStep == 3072)
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log", environment: out)
        #expect(plist["EnvironmentVariables"] as? [String: String] == rollback)
        #expect(WatchdogAgent.passthroughEnvKeys.allSatisfy { !rollback.keys.contains($0) })
    }

    @Test func forwardsDeadlineAdmissionRollbackToProviderJob() {
        // The estimator corrections are on by default; the rollback only takes
        // effect in the launchd-managed provider process if the plist carries it.
        let key = DeadlineAdmissionFixes.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        let out = LaunchAgent.passthroughEnvironment(from: [key: "0", "UNRELATED_SECRET": "excluded"])
        #expect(out == [key: "0"])
        #expect(!DeadlineAdmissionFixes.resolve(environment: out))
        // The job receives the raw value; a trailing line ending still disables.
        let templated = LaunchAgent.passthroughEnvironment(from: [key: "off\n"])
        #expect(templated == [key: "off\n"])
        #expect(!DeadlineAdmissionFixes.resolve(environment: templated))
        #expect(DeadlineAdmissionFixes.resolve(environment: LaunchAgent.passthroughEnvironment(from: [:])))
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: [key: "off", "UNRELATED_SECRET": "excluded"])
        let vars = plist["EnvironmentVariables"] as? [String: String]
        #expect(vars == [key: "off"])
        #expect(!DeadlineAdmissionFixes.resolve(environment: vars ?? [:]))
    }

    @Test func forwardsServingStallRollbacksToProviderJob() {
        // The idle-gated sweep and retained KV segments are on by default; a
        // rollback only takes effect in the launchd provider job if the plist
        // carries it. The watchdog never runs inference.
        let keys = [
            GlobalKVCacheBudget.idleCacheSweepEnvironmentKey,
            EngineV2Factory.segmentRetentionEnvironmentKey,
            EngineV2Factory.segmentHostZerosEnvironmentKey,
        ]
        #expect(keys.allSatisfy { LaunchAgent.inferencePassthroughEnvKeys.contains($0) })
        #expect(keys.allSatisfy { !WatchdogAgent.passthroughEnvKeys.contains($0) })
        let rollback = Dictionary(uniqueKeysWithValues: keys.map { ($0, "0") })
        let out = LaunchAgent.passthroughEnvironment(
            from: rollback.merging(["UNRELATED_SECRET": "excluded"]) { a, _ in a })
        #expect(out == rollback)
        #expect(!GlobalKVCacheBudget.idleCacheSweepEnabled(environment: out))
        #expect(!EngineV2Factory.segmentRetentionEnabled(environment: out))
        let defaults = LaunchAgent.passthroughEnvironment(from: [:])
        #expect(GlobalKVCacheBudget.idleCacheSweepEnabled(environment: defaults))
        #expect(EngineV2Factory.segmentRetentionEnabled(environment: defaults))
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: out)
        #expect(plist["EnvironmentVariables"] as? [String: String] == rollback)
    }

    @Test func forwardsNativeSegmentReleaseSettingToProviderJob() {
        // The SDK returns an idle GLM pool's free KV segments by default; the
        // idle seconds and the `0` rollback only reach the launchd provider job
        // if the plist carries them. The watchdog never runs inference.
        let key = "DARKBLOOM_NATIVE_SEGMENT_RELEASE"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value in ["0", "2.5"] {
            let out = LaunchAgent.passthroughEnvironment(from: [key: value, "UNRELATED_SECRET": "excluded"])
            #expect(out == [key: value])
            let plist = LaunchAgent.makeServicePlist(
                label: "io.darkbloom.provider",
                programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
                logPath: "/tmp/p.log",
                environment: out)
            #expect(plist["EnvironmentVariables"] as? [String: String] == [key: value])
        }
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }

    @Test func forwardsSDKFeatureSwitchesToProviderJob() {
        // 0.10.13 phase D: the SDK reads these switches itself (grammar-aware
        // MTP, Gemma quoted numeric arguments). Whatever their default, the
        // operator's value (`0` = 0.10.12's behaviour) only reaches the launchd
        // provider job if the plist carries it. The watchdog never runs inference.
        for key in ["DARKBLOOM_CBV2_MTP_GRAMMAR", "DARKBLOOM_GEMMA_SCHEMA_COERCION"] {
            #expect(LaunchAgent.passthroughEnvKeys.contains(key))
            #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
            for value in ["0", "1"] {
                let out = LaunchAgent.passthroughEnvironment(from: [key: value, "UNRELATED_SECRET": "excluded"])
                #expect(out == [key: value])
                let plist = LaunchAgent.makeServicePlist(
                    label: "io.darkbloom.provider",
                    programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
                    logPath: "/tmp/p.log",
                    environment: out)
                #expect(plist["EnvironmentVariables"] as? [String: String] == [key: value])
            }
            #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
        }
    }

    @Test func forwardsToolArgumentOrderSwitchToProviderJob() {
        // The SDK reads it once per process: `0` returns Qwen XML tool-call
        // arguments key-sorted, as before generation order was kept. It does
        // not touch a reviewed serving profile.
        let key = "DARKBLOOM_TOOL_ARGUMENT_ORDER"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        let out = LaunchAgent.passthroughEnvironment(from: [key: "0", "UNRELATED_SECRET": "excluded"])
        #expect(out == [key: "0"])
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: out)
        #expect(plist["EnvironmentVariables"] as? [String: String] == [key: "0"])
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]))
    }

    @Test func forwardsMiMoResidencyRollbackToProviderJob() {
        // Standing MiMo residency is the default; the operator's rollback is
        // only effective if it reaches the launchd-managed provider process.
        let out = LaunchAgent.passthroughEnvironment(from: [
            MiMoV26WiredResidency.environmentFlag: "0",
            "UNRELATED_SECRET": "excluded",
        ])
        #expect(out == [MiMoV26WiredResidency.environmentFlag: "0"])
        #expect(!MiMoV26WiredResidency.isEnabled(environment: out))
        #expect(MiMoV26WiredResidency.isEnabled(
            environment: LaunchAgent.passthroughEnvironment(from: [:])))
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: [MiMoV26WiredResidency.environmentFlag: "0"])
        let vars = plist["EnvironmentVariables"] as? [String: String]
        #expect(vars?[MiMoV26WiredResidency.environmentFlag] == "0")
    }

    @Test func forwardsMiMoDecodeKernelRollbacksToProviderJob() {
        // The short-forward decode kernels are on by default in the SDK; each
        // rollback only works if it reaches the launchd-managed provider job.
        let keys = MiMoV26DecodeDefaults.environmentKeys
        #expect(keys.count == 3)
        #expect(keys.allSatisfy { LaunchAgent.inferencePassthroughEnvKeys.contains($0) })
        let rollback = Dictionary(uniqueKeysWithValues: keys.map { ($0, "0") })
        let out = LaunchAgent.passthroughEnvironment(
            from: rollback.merging(["UNRELATED_SECRET": "excluded"]) { a, _ in a })
        #expect(out == rollback)
        #expect(keys.allSatisfy { !MiMoV26DecodeDefaults.isEnabled($0, environment: out) })
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: out)
        #expect(plist["EnvironmentVariables"] as? [String: String] == rollback)
        #expect(WatchdogAgent.passthroughEnvKeys.allSatisfy { !keys.contains($0) })
    }

    @Test func forwardsMiMoExactVerifyRollbacksToProviderJob() {
        // Exact rectangular MTP verification is the MiMo default; turning it
        // back to serial scoring only works if the rollback reaches launchd.
        let keys = [EngineV2SlotFactory.mimoRectangularVerifyEnvironmentKey]
            + MiMoV26DecodeDefaults.verifyEnvironmentKeys
        #expect(keys.count == 3)
        #expect(keys.allSatisfy { LaunchAgent.inferencePassthroughEnvKeys.contains($0) })
        let rollback = Dictionary(uniqueKeysWithValues: keys.map { ($0, "0") })
        let out = LaunchAgent.passthroughEnvironment(from: rollback)
        #expect(out == rollback)
        #expect(EngineV2SlotFactory.nativeMiMoVerificationMode(wantsMTP: true, environment: out)
            == .serialTarget)
    }

    @Test func forwardsGDNPromptKernelRollbackToProviderJob() {
        // The SDK's GDN prompt-kernel probe checks bits, not speed, so the
        // stock-kernel rollback is how an operator recovers from a slower
        // bit-exact kernel. launchd does not inherit the shell: the provider
        // job resolves the foreground's mode only if its plist carries the key.
        let key = GatedDeltaPrefill.envFlag
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "0", " OFF ", "packed", "rows", "typo"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            #expect(GatedDeltaPrefill.Mode(environmentValue: launchd[key])
                == GatedDeltaPrefill.Mode(environmentValue: foreground[key]))
        }
        let rollback = LaunchAgent.passthroughEnvironment(from: [key: "0"])
        #expect(rollback == [key: "0"])
        #expect(GatedDeltaPrefill.Mode(environmentValue: rollback[key]) == .stock)
    }

    @Test func forwardsDeltaCheckpointRollbackToProviderJob() {
        // Delta complete checkpoints are on by default. launchd does not
        // inherit the shell, so the provider job writes complete files only if
        // its plist carries the rollback; the watchdog never writes the cache.
        let key = SSDPrefixCachePolicy.incrementalCheckpointsFlag
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "0", " OFF ", "false", "no", "1", "typo"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            #expect(SSDPrefixCachePolicy.incrementalCheckpoints(environment: launchd)
                == SSDPrefixCachePolicy.incrementalCheckpoints(environment: foreground))
        }
        let rollback = LaunchAgent.passthroughEnvironment(from: [key: "0"])
        #expect(rollback == [key: "0"])
        #expect(!SSDPrefixCachePolicy.incrementalCheckpoints(environment: rollback))
        #expect(SSDPrefixCachePolicy.incrementalCheckpoints(
            environment: LaunchAgent.passthroughEnvironment(from: [:])))
    }

    @Test func forwardsDuplicateIdentityCacheOptInToProviderJob() {
        // The duplicate identity cache is off by default. launchd does not
        // inherit the shell, so an installed provider reuses validated
        // identities only if its plist carries the opt-in; the watchdog never
        // writes the cache.
        let key = SSDPrefixCachePolicy.duplicateIdentityCacheFlag
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "0", " OFF ", "false", "no", "1", "true", "yes", " ON ", "typo"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            #expect(SSDPrefixCachePolicy.duplicateIdentityCache(environment: launchd)
                == SSDPrefixCachePolicy.duplicateIdentityCache(environment: foreground))
        }
        let optIn = LaunchAgent.passthroughEnvironment(from: [key: "1"])
        #expect(optIn == [key: "1"])
        #expect(SSDPrefixCachePolicy.duplicateIdentityCache(environment: optIn))
        #expect(!SSDPrefixCachePolicy.duplicateIdentityCache(
            environment: LaunchAgent.passthroughEnvironment(from: [:])))
        #expect(!SSDPrefixCachePolicy.duplicateIdentityCache(environment: [key: "0"]))
    }

    @Test func forwardsTerminalBeforePublicationRollbackToProviderJob() {
        // The early terminal is on by default for non-native-tracked engines.
        // launchd does not inherit the shell, so an installed provider takes a
        // rollback only if its plist carries it; the watchdog serves no request.
        let key = SSDPrefixCachePolicy.terminalBeforePublicationFlag
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "1", " ON ", "true", "yes", "0", " OFF ", "false", "no", "typo"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            #expect(SSDPrefixCachePolicy.terminalBeforePublication(environment: launchd)
                == SSDPrefixCachePolicy.terminalBeforePublication(environment: foreground))
        }
        let rollback = LaunchAgent.passthroughEnvironment(from: [key: "0"])
        #expect(rollback == [key: "0"])
        #expect(!SSDPrefixCachePolicy.terminalBeforePublication(environment: rollback))
        #expect(SSDPrefixCachePolicy.terminalBeforePublication(
            environment: LaunchAgent.passthroughEnvironment(from: [:])))
    }

    @Test func servicePlistPreservesBothReviewedMixedPrefillSettings() {
        let key = "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "0", "2", "39"] {
            var environment: [String: String] = [:]
            environment[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: environment)
            let forwarded = plist["EnvironmentVariables"] as? [String: String]
            #expect(forwarded?[key] == (value == "0" || value == "2" ? value : nil))
            if value == "0" || value == "2" {
                for type in ["qwen4_moe", "qwen4_moe_text"] {
                    #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(environment, modelType: type))
                    #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(forwarded ?? [:], modelType: type))
                }
            }
        }
    }

    @Test func forwardsQwen4CohortCapRollbacksOnlyAtTargetDefaults() throws {
        // SDK default is `5` for Qwen4-35B-A3B (`qwen4_moe`) and Flash-Next.
        // Forward exact `2` (0.10.26 solo-only rollback), `4` (0.10.25 c4-off rollback),
        // and `5` (explicit SDK default), while dropping parent-injected `=2` and tuning values.
        let key = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "0", "1", "2", "3", "4", "5", "6", " 2 ", " 4 ", " 5 ", "off", "invalid"] {
            var environment = ["UNRELATED_SECRET": "excluded"]
            environment[key] = value
            let expected: [String: String] = (value == "2" || value == "4" || value == "5") ? [key: value!] : [:]
            #expect(LaunchAgent.passthroughEnvironment(from: environment, qwen4ResidencyProjected: false) == expected)
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label,
                programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: environment)
            let encoded = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let decoded = try #require(
                try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
            let forwarded = decoded["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(forwarded == expected, "\(key)=\(String(describing: value))")
        }
        // A 0.10.26 parent's injected `=2` must never persist into the service plist.
        let inheritedParent = [SDKFeatureDefaults.injectedMarkerKey: key, key: "2"]
        #expect(LaunchAgent.passthroughEnvironment(from: inheritedParent, injected: [], qwen4ResidencyProjected: false)[key] == nil)
    }

    @Test func forwardsToolSchemaPassthroughExplicitValueIncludingEmpty() {
        let key = ToolSchemaNormalization.passthroughEnvironmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "0", "1", "off", " 1 "] {
            var environment = ["UNRELATED_SECRET": "excluded"]
            environment[key] = value
            let expected = value.map { [key: $0] } ?? [:]
            let forwarded = LaunchAgent.passthroughEnvironment(from: environment)
            #expect(forwarded == expected, "\(String(describing: value))")
            #expect(
                ToolSchemaNormalization.isPassthroughEnabled(forwarded[key])
                    == ToolSchemaNormalization.isPassthroughEnabled(value),
                "\(String(describing: value))")
        }
    }

    @Test func forwardsMuseGlimmerSpeculativeRowsOptInToProviderJob() {
        // Wide rounds (`wide`) are the default for Muse Glimmer; overrides
        // (`1`, `2`) work on an installed provider only if its plist carries the key.
        let key = MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRowsEnvironmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value: String? in [nil, "", "1", " 1 ", "2", "wide", "typo"] {
            var foreground = ["UNRELATED_SECRET": "excluded"]
            foreground[key] = value
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: foreground)
            let launchd = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(launchd["UNRELATED_SECRET"] == nil)
            #expect(MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRows(environment: launchd).rows
                == MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRows(environment: foreground).rows)
        }
        let optIn = LaunchAgent.passthroughEnvironment(from: [key: "2"])
        #expect(optIn == [key: "2"])
        #expect(MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRows(environment: optIn).rows == .paired)
        let wideOptIn = LaunchAgent.passthroughEnvironment(from: [key: "wide"])
        #expect(wideOptIn == [key: "wide"])
        #expect(MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRows(environment: wideOptIn).rows == .wide)
    }

    @Test func forwardsGemmaRowMappedNAXRollbackWithoutInventingAnOverride() throws {
        let key = "DARKBLOOM_GEMMA4_NAX_ROW_MAP"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        // The SDK owns parsing. Even explicit empty must survive: dropping it
        // would enable the default route in the background provider instead.
        for value: String? in [nil, "", "0", "1", " 0 ", "false"] {
            var environment = ["UNRELATED_SECRET": "excluded"]
            environment[key] = value
            let expected = value.map { [key: $0] } ?? [:]
            #expect(LaunchAgent.passthroughEnvironment(from: environment) == expected)
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label,
                programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: environment)
            let encoded = try PropertyListSerialization.data(
                fromPropertyList: plist, format: .xml, options: 0)
            let decoded = try #require(
                try PropertyListSerialization.propertyList(from: encoded, format: nil)
                    as? [String: Any])
            let forwarded = decoded["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(forwarded == expected)
        }
    }

    @Test func preservesMalformedNonEmptyControlsForRuntimeSecureDefault() {
        let out = LaunchAgent.passthroughEnvironment(from: [
            EngineV2Factory.maxPartialPrefillsKey: "not-an-integer",
            PrefillDeadlineMode.environmentKey: "invalid",
        ])
        #expect(out == [
            EngineV2Factory.maxPartialPrefillsKey: "not-an-integer",
            PrefillDeadlineMode.environmentKey: "invalid",
        ])
        #expect(EngineV2Factory.maxConcurrentPartialPrefills(environment: out) == nil)
        #expect(PrefillDeadlineMode.resolve(environment: out) == .enforce)
    }

    @Test func forwardsResourceDebugOptOutToDaemon() {
        // The MLX resource telemetry is default-on; its documented opt-out
        // (DARKBLOOM_MLX_RESOURCE_DEBUG=0) only works on the launchd service if it
        // is forwarded into the plist. Without this, the daemon can't be quieted.
        let out = LaunchAgent.passthroughEnvironment(
            from: ["DARKBLOOM_MLX_RESOURCE_DEBUG": "0", "PATH": "/usr/bin"])
        #expect(out == ["DARKBLOOM_MLX_RESOURCE_DEBUG": "0"])
    }

    @Test func forwardsMTPKillSwitchToDaemon() {
        let out = LaunchAgent.passthroughEnvironment(
            from: ["DARKBLOOM_CBV2_MTP": "0", "PATH": "/usr/bin"])
        #expect(out == ["DARKBLOOM_CBV2_MTP": "0"])
    }

    @Test func forwardsMTPRectangularCapOverrideToDaemon() {
        // The tighten-only cap override is the operator's lever to reduce
        // rectangular verification short of disabling MTP; it must survive
        // service install/restart.
        let out = LaunchAgent.passthroughEnvironment(
            from: ["DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS": "4", "PATH": "/usr/bin"])
        #expect(out == ["DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS": "4"])
    }

    @Test func excludesConfigBackedGemmaControlsFromDaemonEnvironment() {
        let out = LaunchAgent.passthroughEnvironment(from: [
            "DARKBLOOM_PREFIX_CACHE": "0",
            GemmaOptimizationEnvironment.prefillLayer18Key: "poison",
            GemmaOptimizationEnvironment.weightedUnsortKey: "poison",
            GemmaOptimizationEnvironment.safeR1Key: "poison",
        ])
        #expect(out == ["DARKBLOOM_PREFIX_CACHE": "0"])
    }

    @Test func persistsOperatorDrainRefinementIntoDaemonEnvironment() {
        // Serving defaults to trust. launchd does not inherit the installing
        // shell, so the one legal operator refinement (safe R1 = 1, restore
        // the drain) must be persisted into the plist or the background
        // daemon silently collapses it back to trust.
        let out = LaunchAgent.passthroughEnvironment(from: [
            GemmaOptimizationEnvironment.safeR1Key: "1",
            GemmaOptimizationEnvironment.weightedUnsortKey: "1",
            "PATH": "/usr/bin",
        ])
        // Only safe R1 carries the refinement; the coupled weighted-unsort
        // key stays config-backed and excluded.
        #expect(out == [GemmaOptimizationEnvironment.safeR1Key: "1"])
    }

    @Test func excludesConfigExactGemmaValuesEvenWhenSet() {
        // "0"/"trust" are config/default territory: forwarding them would
        // freeze a past decision into the plist and fight later TOML edits
        // or the serving default.
        for value in ["0", "trust"] {
            #expect(LaunchAgent.passthroughEnvironment(
                from: [GemmaOptimizationEnvironment.safeR1Key: value]).isEmpty)
        }
    }

    @Test func forwardsMLXMemoryGuardKnobsToDaemon() {
        // The MLXMemoryGuard operator knobs only matter in the launchd
        // daemon (the normal `darkbloom start` mode). Without passthrough, a
        // shell export of the cache cap — the advertised recovery lever for
        // the 8 GiB buffer-pool default — would silently no-op there.
        let out = LaunchAgent.passthroughEnvironment(from: [
            "DARKBLOOM_MLX_CACHE_LIMIT_GB": "32",
            "DARKBLOOM_MLX_MEMORY_RESERVE_GB": "12",
            "PATH": "/usr/bin",
        ])
        #expect(out == [
            "DARKBLOOM_MLX_CACHE_LIMIT_GB": "32",
            "DARKBLOOM_MLX_MEMORY_RESERVE_GB": "12",
        ])
    }

    @Test func forwardsKVBackendGuardPathToDaemonAndWatchdog() {
        // The crash-loop guard record has one writer (the launchd watchdog)
        // and several readers (the launchd daemon's engine factory, a
        // shell-invoked status/doctor). A shell-set path override must reach
        // BOTH launchd jobs or the writers and readers split across two
        // files and the guard silently never binds.
        let env = [KVBackendGuardStore.pathEnvKey: "/tmp/guard.json", "PATH": "/usr/bin"]
        #expect(LaunchAgent.passthroughEnvironment(from: env)
            == [KVBackendGuardStore.pathEnvKey: "/tmp/guard.json"])
        #expect(WatchdogAgent.passthroughEnvironment(from: env)
            == [KVBackendGuardStore.pathEnvKey: "/tmp/guard.json"])
    }
}

@Suite("LaunchAgent service plist")
struct LaunchAgentServicePlistTests {
    @Test func memoryPolicySurvivesPlistSerializationAndRestartRefresh() throws {
        let key = SystemMemory.availabilityEnvironmentKey
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider.test", programArguments: ["/test/darkbloom"],
            logPath: "/test/provider.log", environment: [key: "free-only"])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("provider.plist")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: path)
        try LaunchAgent.refreshTerminationAllowance(at: path)
        let restored = try #require(PropertyListSerialization.propertyList(
            from: Data(contentsOf: path), format: nil) as? [String: Any])
        let environment = try #require(restored["EnvironmentVariables"] as? [String: String])
        #expect(environment[key] == "free-only")
        #expect(restored["ExitTimeOut"] as? Int == 3660)
    }

    @Test(
        "installed service plist retains prefill controls for launchd restarts",
        arguments: [PrefillDeadlineMode.off, PrefillDeadlineMode.enforce]
    )
    func prefillControlsSurviveInstallAndRestart(mode: PrefillDeadlineMode) throws {
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: [
                EngineV2Factory.maxPartialPrefillsKey: "0",
                PrefillDeadlineMode.environmentKey: mode.rawValue,
                "UNRELATED_SECRET": "excluded",
            ]
        )

        // Installation serializes this dictionary to disk. Both manual and
        // watchdog restarts kickstart the same provider job, so this persisted
        // EnvironmentVariables map is the environment used after either path.
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        let installed = try #require(
            PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any]
        )
        #expect((installed["EnvironmentVariables"] as? [String: String]) == [
            EngineV2Factory.maxPartialPrefillsKey: "0",
            PrefillDeadlineMode.environmentKey: mode.rawValue,
        ])
    }

    @Test func autoStartsAtLoadAndForwardsAllowlistedEnv() {
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: [
                "DARKBLOOM_PREFIX_CACHE": "0",
                GemmaOptimizationEnvironment.prefillLayer18Key: "poison",
                GemmaOptimizationEnvironment.weightedUnsortKey: "poison",
                GemmaOptimizationEnvironment.safeR1Key: "poison",
                "PATH": "/usr/bin",
            ]
        )
        // RunAtLoad=true so a rebooted / auto-login box restarts (and re-attests via
        // APNs) with no human; KeepAlive stays false to avoid racing the self-updater.
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? Bool == false)
        #expect((plist["EnvironmentVariables"] as? [String: String]) == ["DARKBLOOM_PREFIX_CACHE": "0"])
    }

    @Test func persistsDrainRefinementIntoServicePlist() {
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: [
                GemmaOptimizationEnvironment.safeR1Key: "1",
                "PATH": "/usr/bin",
            ]
        )
        #expect((plist["EnvironmentVariables"] as? [String: String])
            == [GemmaOptimizationEnvironment.safeR1Key: "1"])
    }

    @Test func omitsEnvironmentWhenNoAllowlistedVarsSet() {
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: ["PATH": "/usr/bin"]
        )
        #expect(plist["EnvironmentVariables"] == nil)
        #expect(plist["RunAtLoad"] as? Bool == true)
    }

    @Test func customConfigFlagAndAbsolutePathStayAdjacent() throws {
        let arguments = LaunchAgent.serviceProgramArguments(
            binaryPath: "/usr/local/bin/darkbloom",
            coordinatorURL: "wss://api.darkbloom.dev/ws/provider",
            models: ["org/model"],
            configPath: URL(fileURLWithPath: "/tmp/custom provider.toml")
        )
        let flagIndex = try #require(arguments.firstIndex(of: "--config"))
        #expect(arguments[flagIndex + 1] == "/tmp/custom provider.toml")
    }

    @Test func defaultConfigPathRemainsImplicit() {
        let arguments = LaunchAgent.serviceProgramArguments(
            binaryPath: "/usr/local/bin/darkbloom",
            coordinatorURL: "wss://api.darkbloom.dev/ws/provider",
            models: [],
            configPath: nil
        )
        #expect(!arguments.contains("--config"))
    }

    @Test func idlePolicyIsNeverBakedIntoTheServiceArgv() {
        // `[backend] idle_timeout_mins` is the single authority: `darkbloom idle`
        // + `darkbloom restart` must be able to change the policy without a
        // plist rewrite, so the daemon argv carries no `--idle-timeout`.
        let arguments = LaunchAgent.serviceProgramArguments(
            binaryPath: "/usr/local/bin/darkbloom",
            coordinatorURL: "wss://api.darkbloom.dev/ws/provider",
            models: ["org/model"],
            configPath: nil
        )
        #expect(!arguments.contains("--idle-timeout"))
    }

    @Test func forwardsIdleResidencyHeartbeatAndCBv2RollbackSwitches() {
        let keys = [
            IdleResidencyHeartbeat.environmentKey,
            "DARKBLOOM_CBV2_IDLE_WAKE",
            "DARKBLOOM_CBV2_IDLE_WAKE_LONG_BACKOFF",
            "DARKBLOOM_CBV2_IDLE_WAKE_COALESCE",
            "DARKBLOOM_CBV2_WARM_FINISHING_CLAIM",
            "DARKBLOOM_CBV2_FINISHING_LANE_MAX_TOKENS",
            "DARKBLOOM_CBV2_PREFILL_COMPLETION_PUBLISH",
        ]
        var env: [String: String] = ["UNRELATED_SECRET": "drop"]
        for key in keys { env[key] = "0" }
        let forwarded = LaunchAgent.passthroughEnvironment(from: env)
        for key in keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(forwarded[key] == "0", "\(key)")
        }
        #expect(forwarded["UNRELATED_SECRET"] == nil)
    }
}
