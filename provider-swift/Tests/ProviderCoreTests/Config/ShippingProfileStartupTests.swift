// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// The Qwen4-35B-A3B shipping profile applies at process start (`SDKFeatureDefaults.apply` in `main.swift`), from the
/// process's own arguments, environment and GPU, so a relaunch, `restart` or update picks up the current profile. It
/// fills only keys the operator left unset, is recorded as built in, and never reaches a service plist.
@Suite("Shipping profile at process start")
struct ShippingProfileStartupTests {
    static let a3b = Qwen4ModelIdentity.qwen4MoERegistryModelID
    static let ultra = ("Apple M5 Ultra", "applegpu_g17d")
    static let m5Max = ("Apple M5 Max", "applegpu_g17s")
    static let installed = SDKFeatureDefaults.shippingProfiles["applegpu_g17d"] ?? [:]
    static let binary = "/bin/darkbloom"

    /// The whole profile's settings; nil for a start that takes none or the shared form.
    static func profile(_ arguments: [String], _ environment: [String: String] = [:], saved: [String] = [],
                        device: (String, String) = ShippingProfileStartupTests.ultra) -> [String: String]? {
        let profile = SDKFeatureDefaults.shippingProfile(arguments: arguments, environment: environment,
            saved: { .init(enabledModels: saved) }, unprovenFlashNextLoads: false, device: { (device.0, device.1) })
        return profile?.isShared == true ? nil : profile?.settings
    }

    /// What `apply` sets: the profile over chip defaults, less every key the operator set.
    static func applied(_ profile: [String: String]?, _ environment: [String: String] = [:],
                        onByDefault: [String] = []) -> SDKFeatureDefaults.Plan {
        SDKFeatureDefaults.plan(onByDefault: onByDefault, shippingProfile: profile ?? [:], environment: environment)
    }

    @Test func everyServingStartShapeOfOneA3BModelTakesTheProfile() {
        #expect(Self.installed.count == SDKFeatureDefaults.qwen4A3BUltraSettings.count)
        let network = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: [Self.a3b], configPath: nil)
        let both = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: [Self.a3b], configPath: nil,
            localEndpoint: LaunchAgent.LocalEndpointOptions(enabled: true, port: 8100))
        let onlyMe = LaunchAgent.localProgramArguments(
            binaryPath: Self.binary, models: [Self.a3b], configPath: nil, port: 8100, bind: "127.0.0.1", noAuth: false)
        let shapes: [[String]] = [
            network, both, onlyMe,
            [Self.binary, "start", "--foreground", "--model", Self.a3b],
            [Self.binary, "start", "--local", "--here", "--model", Self.a3b],
            [Self.binary, "start", "--local", "--here", "--solo", "--model", Self.a3b],
            // The installing `start`: applied there too, never written into the plist (below).
            [Self.binary, "start", "--model", Self.a3b],
            [Self.binary, "start", "--foreground", "--model", Qwen4ModelIdentity.qwen4MoEArtifactModelID],
            [Self.binary, "start", "--foreground", "--model", Qwen4ModelIdentity.qwen4MoEUpstreamModelID],
        ]
        for arguments in shapes {
            #expect(Self.profile(arguments) == Self.installed, "\(arguments)")
        }
        // `--local --here` naming no model serves the saved selection: one A3B model takes the profile.
        let here = [Self.binary, "start", "--local", "--here", "--solo"]
        #expect(Self.profile(here, saved: [Self.a3b]) == Self.installed)
        for saved in [[], [Self.a3b, "gemma-4-26b-qat-4bit"], ["gemma-4-26b-qat-4bit"]] {
            #expect(Self.profile(here, saved: saved) == nil, "\(saved)")
        }
        #expect(Self.profile(here + ["--all"], saved: [Self.a3b]) == nil)
        // A start that picks its models later (the picker) takes none; a foreground start naming none serves the
        // saved selection, as `--here` does.
        #expect(Self.profile([Self.binary, "start"], saved: [Self.a3b]) == nil)
        #expect(Self.profile([Self.binary, "start", "--foreground"], saved: [Self.a3b]) == Self.installed)
        #expect(Self.profile([Self.binary, "start", "--foreground", "--all"], saved: [Self.a3b]) == nil)
        let found = SDKFeatureDefaults.shippingProfile(
            arguments: network, environment: [:], device: { (Self.ultra.0, Self.ultra.1) })
        #expect(found?.name == "Qwen4-35B-A3B, Apple M5 Ultra")
    }

    @Test func excludedStartsChipsAndSwitchesTakeNone() {
        let direct = [Self.binary, "start", "--foreground", "--model", Self.a3b]
        let excluded: [[String]] = [
            LaunchAgent.clusterMemberProgramArguments(
                binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", configPath: nil),
            direct + ["--cluster-member"],
            direct + ["--cluster-member=true"],
            [Self.binary, "start", "--local", "--distributed", "--model", Self.a3b],
            direct + ["--distributed=true"],
            direct + ["--model", "gemma-4-26b-qat-4bit"],
            LaunchAgent.serviceProgramArguments(
                binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example",
                models: [Self.a3b, "gemma-4-26b-qat-4bit"], configPath: nil),
            [Self.binary, "start", "--foreground", "--model=\(Self.a3b)"],
            [Self.binary, "start", "--foreground", "--model", "gemma-4-26b-qat-4bit"],
            [Self.binary, "start", "--foreground", "--model", Qwen4ModelIdentity.registryModelID],
            [Self.binary, "start", "--foreground", "--model"],
            [Self.binary, "benchmark", "--model", Self.a3b],
            [Self.binary, "models", "list"],
            [Self.binary],
        ]
        for arguments in excluded {
            #expect(Self.profile(arguments) == nil, "\(arguments)")
        }
        for device in [("Apple M4 Max", "applegpu_g16s"), ("Apple M5 Ultra", "applegpu_g17s"),
                       ("Apple M5 Max", "applegpu_g17d"), Self.m5Max] {
            #expect(Self.profile(direct, device: device) == nil, "\(device)")
        }
        // A kernel profile keeps every shipping setting out, as does the whole-profile switch at exactly `0`.
        for raw in ["", "0", "P1"] {
            #expect(Self.profile(direct, ["DARKBLOOM_QWEN4_KERNEL_PROFILE": raw]) == nil, "\(raw)")
        }
        let key = SDKFeatureDefaults.shippingProfileKey
        #expect(key == "DARKBLOOM_QWEN4_SHIPPING_PROFILE")
        #expect(Self.profile(direct, [key: "0"]) == nil)
        for raw in ["1", "off", "false", ""] {
            #expect(Self.profile(direct, [key: raw]) == Self.installed, "\(raw)")
        }
        // The device is read only when everything else matches.
        var deviceReads = 0
        _ = SDKFeatureDefaults.shippingProfile(arguments: [Self.binary, "models", "list"], environment: [:],
                                               device: { deviceReads += 1; return (Self.ultra.0, Self.ultra.1) })
        #expect(deviceReads == 0)
    }

    @Test func operatorValuesWinAndEmptyValuesAreUnset() {
        let plan = Self.applied(Self.installed)
        #expect(plan.set.filter { $0.key != SDKFeatureDefaults.injectedMarkerKey } == Self.installed)
        #expect(plan.injected == Self.installed.keys.sorted())
        #expect(plan.set[SDKFeatureDefaults.injectedMarkerKey] == Self.installed.keys.sorted().joined(separator: ","))
        #expect(plan.operatorShippingKeys.isEmpty)
        for setting in SDKFeatureDefaults.qwen4A3BUltraSettings {
            // Any operator value wins: the profile's own, its rollback or another value of the key's rule.
            for value in [setting.value, setting.rollback, "garbage"] {
                let kept = Self.applied(Self.installed, [setting.key: value])
                #expect(kept.set[setting.key] == nil, "\(setting.key)=\(value)")
                #expect(kept.operatorShippingKeys == [setting.key], "\(setting.key)=\(value)")
                #expect(kept.injected.count == Self.installed.count - 1, "\(setting.key)=\(value)")
            }
            // An empty value is unset, as the LaunchAgent drops it.
            #expect(Self.applied(Self.installed, [setting.key: ""]).set[setting.key] == setting.value, "\(setting.key)")
        }
    }

    @Test func profileValuesBeatChipDefaultsAndChildrenDecideAgain() {
        let key = "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH"
        #expect(SDKFeatureDefaults.injectableKeys.contains(key))
        // A profile value beats a chip default for the same key; an operator value beats both.
        #expect(Self.applied([key: "7"], onByDefault: [key]).set[key] == "7")
        #expect(Self.applied([key: "7"], [key: "0"], onByDefault: [key]).set[key] == nil)
        #expect(Self.applied([:], onByDefault: [key]).set[key] == "1")

        // A child inherits the parent's applied environment and marker: the profile keys are the
        // release's there too, decided again by the child's own start.
        let parent = Self.applied(Self.installed).set
        for profileKey in Self.installed.keys {
            #expect(SDKFeatureDefaults.isInjected(profileKey, in: parent, injected: []), "\(profileKey)")
        }
        let otherCommand = Self.applied(nil, parent)
        #expect(Set(otherCommand.unset).isSuperset(of: Self.installed.keys))
        #expect(otherCommand.set.isEmpty)
        let sameStart = Self.applied(Self.installed, parent)
        #expect(sameStart.unset.isEmpty)
        #expect(sameStart.set == parent)
        // A marked profile key is the release's at any value (an operator value is never marked): an older
        // release's value is decided again (`ShippingProfileServedModelsTests`).
        let stripe = EngineV2Factory.qwen4A3BStripeKey
        var older = parent
        older[stripe] = "4096"
        #expect(SDKFeatureDefaults.isInjected(stripe, in: older, injected: []))
        let decidedAgain = Self.applied(Self.installed, older)
        #expect(decidedAgain.set[stripe] == "2048" && decidedAgain.operatorShippingKeys.isEmpty)
        // The operator's value is never in the marker, so it stays the operator's.
        var operatorStripe = parent
        operatorStripe[SDKFeatureDefaults.injectedMarkerKey] = Self.installed.keys.filter { $0 != stripe }.sorted()
            .joined(separator: ",")
        operatorStripe[stripe] = "4096"
        #expect(!SDKFeatureDefaults.isInjected(stripe, in: operatorStripe, injected: []))
        let kept = Self.applied(Self.installed, operatorStripe)
        #expect(kept.set[stripe] == nil && !kept.unset.contains(stripe))
        #expect(kept.operatorShippingKeys == [stripe])
    }

    @Test func aRelaunchFromAnOlderPlistTakesTheCurrentProfile() {
        // An installed job's plist carries its argv and the operator's settings only; launchd, `restart`
        // and an update relaunch it as it is, and the process applies the profile of the running release.
        let arguments = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: [Self.a3b], configPath: nil)
        let plistEnvironment = ["DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_CBV2_STEP_TOKENS": "2048"]
        let plan = Self.applied(Self.profile(arguments, plistEnvironment), plistEnvironment)
        var expected = Self.installed
        expected["DARKBLOOM_CBV2_STEP_TOKENS"] = nil
        #expect(plan.set.filter { $0.key != SDKFeatureDefaults.injectedMarkerKey } == expected)
        #expect(plan.operatorShippingKeys == ["DARKBLOOM_CBV2_STEP_TOKENS"])
        #expect(plan.set[EngineV2Factory.qwen4A3BStripeKey] == "2048")
    }

    @Test func aPlistWrittenByAProcessThatAppliedTheProfileCarriesOperatorSettingsOnly() throws {
        let arguments = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: [Self.a3b], configPath: nil)
        let operatorSettings = ["DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE": "0"]
        let process = Self.applied(Self.installed, operatorSettings).set
            .merging(operatorSettings) { _, operatorValue in operatorValue }
        let installedKeys = Set(Self.installed.keys).subtracting(operatorSettings.keys)
        for injected in [installedKeys, Set<String>()] {
            #expect(LaunchAgent.passthroughEnvironment(
                from: process, injected: injected, qwen4ResidencyProjected: false) == operatorSettings)
        }
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label, programArguments: arguments,
            logPath: "/tmp/shipping-profile-startup-test.log", environment: process)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(decoded["EnvironmentVariables"] as? [String: String] == operatorSettings)
    }

    @Test func theSummaryAndStartupLineNameEveryBuiltInSetting() {
        let summary = SDKFeatureDefaults.summary(
            environment: Self.installed, injected: Set(Self.installed.keys), shippingProfile: Self.installed,
            spansBuilds: [], grammarBuilds: [])
        for (key, value) in Self.installed {
            #expect(summary?.contains("\(key)=\(value)") == true, "\(key)")
        }
        #expect(summary?.contains("DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE=2048") == true)
        #expect(SDKFeatureDefaults.shippingProfileLine(
            name: "Qwen4-35B-A3B, Apple M5 Ultra", applied: 85, operatorKeys: ["DARKBLOOM_CBV2_STEP_TOKENS"])
            == "Shipping profile (Qwen4-35B-A3B, Apple M5 Ultra): 85 built-in settings; 1 left to operator values "
                + "(DARKBLOOM_CBV2_STEP_TOKENS)")
        #expect(SDKFeatureDefaults.shippingProfileLine(name: "Qwen4-35B-A3B, Apple M5 Ultra", applied: 86, operatorKeys: [])
            == "Shipping profile (Qwen4-35B-A3B, Apple M5 Ultra): 86 built-in settings; 0 left to operator values")
    }

    @Test func applySetsTheProfileAndRecordsItAsBuiltIn() async {
        await #expect(processExitsWith: .success) {
            let key = "DARKBLOOM_CBV2_STEP_TOKENS"
            setenv(key, "4096", 1)
            let profile = SDKFeatureDefaults.shippingProfile(
                arguments: ["/bin/darkbloom", "start", "--foreground", "--model", "qwen4-35b-a3b"],
                environment: ProcessInfo.processInfo.environment,
                device: { ("Apple M5 Ultra", "applegpu_g17d") })
            let settings = profile?.settings ?? [:]
            #expect(settings.count == SDKFeatureDefaults.qwen4A3BUltraSettings.count)
            let injected = SDKFeatureDefaults.apply(
                onByDefault: [], environment: ProcessInfo.processInfo.environment, shippingProfile: profile)
            let environment = ProcessInfo.processInfo.environment
            #expect(environment[key] == "4096")
            #expect(environment[EngineV2Factory.qwen4A3BStripeKey] == "2048")
            #expect(Set(injected) == Set(settings.keys).subtracting([key]))
            #expect(SDKFeatureDefaults.injectedKeys == Set(settings.keys).subtracting([key]))
            #expect(SDKFeatureDefaults.appliedShippingProfileLine
                == "Shipping profile (Qwen4-35B-A3B, Apple M5 Ultra): \(settings.count - 1) built-in settings; "
                    + "1 left to operator values (\(key))")
            #expect(SDKFeatureDefaults.summary()?.contains("DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE=2048") == true)
            #expect(LaunchAgent.passthroughEnvironment(from: environment, qwen4ResidencyProjected: false)[key] == "4096")
            #expect(LaunchAgent.passthroughEnvironment(
                from: environment, qwen4ResidencyProjected: false)[EngineV2Factory.qwen4A3BStripeKey] == nil)
        }
    }
}
