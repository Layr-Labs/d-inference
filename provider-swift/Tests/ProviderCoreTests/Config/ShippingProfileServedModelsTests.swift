// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// A shipping profile is measured for one model served alone and applies process-wide. The start decides it from the
/// models it actually serves (`SDKFeatureDefaults.servedModels`), the process then loads no other model
/// (`SDKFeatureDefaults.shippingProfileRefusal`), and a child or re-exec decides it again for its own release. A start
/// that may serve others takes the shared form (`SharedShippingProfileTests`).
@Suite("Shipping profile follows the served models")
struct ShippingProfileServedModelsTests {
    static let a3b = Qwen4ModelIdentity.qwen4MoERegistryModelID
    static let gemma = "gemma-4-26b-qat-4bit"
    static let installed = SDKFeatureDefaults.shippingProfiles["applegpu_g17d"] ?? [:]
    static let binary = "/bin/darkbloom"
    static let network = LaunchAgent.serviceProgramArguments(
        binaryPath: binary, coordinatorURL: "wss://coordinator.example", models: [a3b], configPath: nil)

    /// The profile a start applies on an M5 Ultra, with its config's selection and Autopilot consent, and whether
    /// launchd runs it with that config naming `[backend] enabled_models`.
    static func profile(
        _ arguments: [String], enabled: [String] = [], autopilot: Bool = false, pinned: Bool = false,
        environment: [String: String] = [:]
    ) -> SDKFeatureDefaults.ShippingProfile? {
        SDKFeatureDefaults.shippingProfile(
            arguments: arguments, environment: environment,
            saved: { .init(enabledModels: enabled, autopilotConsent: autopilot) }, pinnedSelection: { pinned },
            unprovenFlashNextLoads: false, device: { ("Apple M5 Ultra", "applegpu_g17d") })
    }

    static func applied(model: String = a3b, settings: [String: String] = installed)
        -> SDKFeatureDefaults.AppliedShippingProfile {
        .init(name: "Qwen4-35B-A3B, Apple M5 Ultra", model: model, settings: settings)
    }

    @Test func launchdsChildDecidesForTheSavedSelectionOverItsBakedModels() {
        // `darkbloom switch` saves the selection in the config and leaves the job's `--model`s as `start` wrote them;
        // launchd's child serves the saved selection (`LaunchAgent.usesPinnedModelSelection`), and so decides.
        #expect(Self.profile(Self.network, enabled: [Self.a3b, Self.gemma], pinned: true)?.isShared == true)
        #expect(Self.profile(Self.network, enabled: [Self.gemma], pinned: true) == nil)
        #expect(Self.profile(Self.network, enabled: [], pinned: true)?.isShared == true, "every model on this Mac")
        // The reverse: a job started on another model, switched to the A3B alone, takes the whole profile at its
        // next relaunch, never part of it.
        let switched = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: [Self.gemma], configPath: nil)
        #expect(Self.profile(switched, enabled: [Self.a3b], pinned: true)?.settings == Self.installed)
        #expect(Self.profile(switched, enabled: [Self.a3b], pinned: true)?.model == Self.a3b)
        // A foreground start launchd does not run keeps explicit `--model` priority.
        #expect(Self.profile(Self.network, enabled: [Self.a3b, Self.gemma])?.settings == Self.installed)
        #expect(Self.profile(switched, enabled: [Self.a3b]) == nil)
    }

    @Test func aRefusedFlashNextBesideTheA3BTakesTheSharedForm() {
        let selected = [Self.a3b, Qwen4ModelIdentity.registryModelID]
        let both = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: selected, configPath: nil)
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            // Not the exclusive one, which would refuse a later switch or placement the selection allows today.
            #expect(Self.profile(both)?.isShared == true)
            let saved = Self.profile(Self.network, enabled: selected, pinned: true)
            #expect(saved?.isShared == true && saved?.model == Self.a3b)
            #expect(Self.profile(Self.network, enabled: selected + [Self.gemma], pinned: true)?.isShared == true)
            #expect(Self.profile(Self.network, enabled: [Qwen4ModelIdentity.registryModelID], pinned: true) == nil)
        }
    }

    @Test func autopilotConsentIsNeverOneModelOnANetworkStart() {
        #expect(Self.profile(Self.network, autopilot: true)?.isShared == true)
        #expect(Self.profile(Self.network, enabled: [Self.a3b], autopilot: true, pinned: true)?.isShared == true)
        let both = LaunchAgent.serviceProgramArguments(
            binaryPath: Self.binary, coordinatorURL: "wss://coordinator.example", models: [Self.a3b], configPath: nil,
            localEndpoint: LaunchAgent.LocalEndpointOptions(enabled: true, port: 8100))
        #expect(Self.profile(both, autopilot: true)?.isShared == true)
        // Only me serves no Autopilot set.
        let onlyMe = LaunchAgent.localProgramArguments(
            binaryPath: Self.binary, models: [Self.a3b], configPath: nil, port: 8100, bind: "127.0.0.1", noAuth: false)
        #expect(Self.profile(onlyMe, autopilot: true)?.settings == Self.installed)
        #expect(Self.profile([Self.binary, "start", "--local", "--here"], enabled: [Self.a3b], autopilot: true)?
            .settings == Self.installed)
    }

    @Test func launchdIsAskedOnlyForANetworkServingStart() {
        var asked = 0
        func profile(_ arguments: [String]) -> SDKFeatureDefaults.ShippingProfile? {
            SDKFeatureDefaults.shippingProfile(
                arguments: arguments, environment: [:], saved: { .init(enabledModels: [Self.a3b]) },
                pinnedSelection: { asked += 1; return false }, device: { ("Apple M5 Ultra", "applegpu_g17d") })
        }
        let onlyMe = LaunchAgent.localProgramArguments(
            binaryPath: Self.binary, models: [Self.a3b], configPath: nil, port: 8100, bind: "127.0.0.1", noAuth: false)
        let others = [onlyMe, [Self.binary, "start", "--local", "--here"],
                      [Self.binary, "start", "--model", Self.a3b], [Self.binary, "models", "list"]]
        for arguments in others {
            _ = profile(arguments)
        }
        #expect(asked == 0)
        _ = profile(Self.network)
        #expect(asked == 1)
        // A config this start cannot read decides no profile for a serving start.
        #expect(SDKFeatureDefaults.shippingProfile(arguments: Self.network, environment: [:], saved: { nil },
            device: { ("Apple M5 Ultra", "applegpu_g17d") }) == nil)
    }

    @Test func aProfiledProcessLoadsOnlyItsBuild() throws {
        let applied = Self.applied()
        // Every ID of the same qualified build takes the same profile alone.
        for id in [Self.a3b, Qwen4ModelIdentity.qwen4MoEArtifactModelID, Qwen4ModelIdentity.qwen4MoEUpstreamModelID] {
            #expect(SDKFeatureDefaults.shippingProfileRefusal(loading: [id], applied: applied) == nil, "\(id)")
        }
        // Another model, Flash-Next included (it shares the Qwen4 kernels), and a selection that adds one.
        for models in [[Self.gemma], [Qwen4ModelIdentity.registryModelID], [Self.a3b, Self.gemma]] {
            let reason = try #require(SDKFeatureDefaults.shippingProfileRefusal(loading: models, applied: applied))
            let other = try #require(models.last)
            #expect(reason.hasPrefix("'\(other)' does not load in this process: it started with the shipping "
                + "profile (Qwen4-35B-A3B, Apple M5 Ultra) for \(Self.a3b) alone"))
            #expect(reason.contains("(DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS, DARKBLOOM_CBV2_MTP_ACCOUNTING, "
                + "DARKBLOOM_CBV2_MTP_COLD_REFRESH, DARKBLOOM_CBV2_STEP_TOKENS, DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT, "
                + "DARKBLOOM_QWEN4_WIRED_LIMIT, MLX_ENABLE_TF32)"))
            #expect(reason.contains("\(SDKFeatureDefaults.shippingProfileKey)=0 turns it off"))
            for (key, value) in Self.installed {
                #expect(!reason.contains("\(key)=\(value)"), "a refusal names keys, never their values")
            }
        }
        // Keys the operator kept are not the profile's: only the ones this process set are named.
        var kept = Self.installed
        for key in SDKFeatureDefaults.processWideShippingKeys where key != "MLX_ENABLE_TF32" { kept[key] = nil }
        let tf32 = try #require(SDKFeatureDefaults.shippingProfileRefusal(
            loading: [Self.gemma], applied: Self.applied(settings: kept)))
        #expect(tf32.contains("process-wide (MLX_ENABLE_TF32)"))
        // Nothing to guard without a profile, or when operator values kept every setting.
        #expect(SDKFeatureDefaults.shippingProfileRefusal(loading: [Self.gemma], applied: nil) == nil)
        #expect(SDKFeatureDefaults.shippingProfileRefusal(loading: [Self.gemma], applied: Self.applied(settings: [:]))
            == nil)
        #expect(Self.applied(settings: [:]).limitsLoads == false && applied.limitsLoads)
        // The silent form names the same model the refusal does, and nothing without a limiting profile.
        #expect(SDKFeatureDefaults.modelRefusedByShippingProfile([Self.a3b, Self.gemma], applied: applied) == Self.gemma)
        #expect(SDKFeatureDefaults.modelRefusedByShippingProfile([Self.gemma], applied: Self.applied(settings: [:]))
            == nil)
        // The named keys are all the profile's.
        #expect(Set(SDKFeatureDefaults.processWideShippingKeys).isSubset(of: Self.installed.keys))
    }

    @Test func applyRecordsTheProfileTheGuardEnforcesAndTheOffSwitchLeavesNone() async {
        await #expect(processExitsWith: .success) { ShippingProfileServedModelsTests.applyInThisProcess(off: true) }
        await #expect(processExitsWith: .success) { ShippingProfileServedModelsTests.applyInThisProcess(off: false) }
    }

    /// `apply` for the launchd A3B job, with the whole-profile switch at `0` when `off`, then the guard it leaves.
    /// Run in a child process: `apply` changes the process.
    static func applyInThisProcess(off: Bool) {
        #expect(SDKFeatureDefaults.shippingProfileRefusal(loading: [gemma]) == nil)
        let profile = Self.profile(network, environment: off ? [SDKFeatureDefaults.shippingProfileKey: "0"] : [:])
        #expect((profile == nil) == off)
        SDKFeatureDefaults.apply(onByDefault: [], environment: [:], shippingProfile: profile)
        #expect(SDKFeatureDefaults.appliedProfile?.model == (off ? nil : a3b))
        #expect(SDKFeatureDefaults.appliedProfile?.settings == (off ? nil : installed))
        // What Autopilot planning reads (`ProviderLoop.autopilotPlannable`): limited only with the profile on.
        #expect((SDKFeatureDefaults.appliedProfile?.limitsLoads == true) == !off)
        #expect((SDKFeatureDefaults.modelRefusedByShippingProfile([gemma], applied: SDKFeatureDefaults.appliedProfile)
            == nil) == off)
        #expect((SDKFeatureDefaults.shippingProfileRefusal(loading: [gemma]) == nil) == off)
        #expect(SDKFeatureDefaults.shippingProfileRefusal(loading: [Qwen4ModelIdentity.qwen4MoEArtifactModelID]) == nil)
    }

    /// An in-place update re-execs with the running process's environment (`ProcessLifecycle.execCurrentProcess`):
    /// the older release's marked profile values, whatever they were, are dropped and this release decides again.
    @Test func aReExecDecidesTheProfileAgainForItsOwnRelease() {
        let marker = SDKFeatureDefaults.injectedMarkerKey
        let stripe = EngineV2Factory.qwen4A3BStripeKey
        let steps = "DARKBLOOM_CBV2_STEP_TOKENS"
        // An older release set other values and a key this release no longer sets.
        let retired = "DARKBLOOM_QWEN4_RETIRED_PROFILE_ARM"
        var older = Self.installed
        older[stripe] = "4096"
        older[steps] = "4160"
        older[retired] = "1"
        older[marker] = older.keys.filter { $0 != marker }.sorted().joined(separator: ",")
        var environment = older
        environment["DARKBLOOM_PREFIX_CACHE"] = "0"
        let profileKeys = SDKFeatureDefaults.shippingProfileKeys.union([retired])

        // The same start, still profiled: this release's values, the retired key unset, an operator value kept.
        let again = SDKFeatureDefaults.plan(onByDefault: [], shippingProfile: Self.installed,
                                            environment: environment, profileKeys: profileKeys)
        #expect(again.set[stripe] == "2048" && again.set[steps] == "6208")
        #expect(again.unset == [retired])
        #expect(again.set["DARKBLOOM_PREFIX_CACHE"] == nil && !again.unset.contains("DARKBLOOM_PREFIX_CACHE"))
        #expect(again.operatorShippingKeys.isEmpty)

        // The same start no longer profiled (this release decides for the saved selection): nothing of it stays.
        let none = SDKFeatureDefaults.plan(onByDefault: [], environment: environment, profileKeys: profileKeys)
        #expect(Set(none.unset) == Set(older.keys))
        #expect(none.set.isEmpty)

        // An unmarked value is the operator's, even at a profile value; a marker naming a key no profile ever set is
        // not trusted.
        let operatorOnly = SDKFeatureDefaults.plan(onByDefault: [], shippingProfile: Self.installed,
            environment: [stripe: "4096", "DARKBLOOM_CBV2_MTP": "1", marker: "DARKBLOOM_CBV2_MTP"])
        #expect(operatorOnly.set[stripe] == nil && operatorOnly.operatorShippingKeys == [stripe])
        #expect(!operatorOnly.unset.contains("DARKBLOOM_CBV2_MTP"))
        // Without the retired key listed, its marked value would be kept as the operator's: list retired keys.
        #expect(!SDKFeatureDefaults.plan(onByDefault: [], environment: environment).unset.contains(retired))
        #expect(SDKFeatureDefaults.retiredShippingKeys.isDisjoint(with: Self.installed.keys))
    }
}
