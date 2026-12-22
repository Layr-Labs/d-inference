import CoreImage
import DarkbloomClusterProtocol
@testable import DarkbloomClusterRuntime
import DarkbloomProcessHardening
import Foundation
import ImageIO
import MLXLMCommon
import MLXVLM
import Testing
@testable import ProviderCore

/// The serving process keeps only the variables it uses, holds Core Image's
/// and ImageIO's diagnostics at `0`, and reports `env_scrubbed` from what it
/// finds rather than from having tried. Every case here reads a dictionary;
/// none changes this test process's environment except to hold those
/// settings at `0`, as `darkbloom` itself does.
@Suite("Serving environment")
struct ServingProcessEnvironmentTests {
    static let dump = "7 png dump-intermediates dump-outputs"
    static let launchd: [String: String] = [
        "HOME": "/Users/provider", "USER": "provider", "LOGNAME": "provider", "SHELL": "/bin/zsh",
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": "/var/folders/xx/T/", "XPC_SERVICE_NAME": "io.darkbloom",
        "XPC_FLAGS": "0x0", "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0", "SSH_AUTH_SOCK": "/private/tmp/listeners",
        "LANG": "en_US.UTF-8", "LC_ALL": "C",
    ]

    /// Every Core Image and ImageIO setting held at `0`, as at launch.
    static let pinned = Dictionary(uniqueKeysWithValues: CoreImageDiagnostics.pinnedKeys.map { ($0, "0") })

    /// `launchd` with those settings held at `0`: a serving process's
    /// environment after launch.
    static let held = launchd.merging(pinned) { _, new in new }

    /// No stored preference.
    static func noPreference(_: String) -> String? { nil }

    /// `disallowedKeys` for an environment in which this process set nothing.
    static func disallowed(_ environment: [String: String]) -> [String] {
        ServingProcessEnvironment.disallowedKeys(in: environment, injected: [], qwen4ResidencyProjected: false)
    }

    /// A preference reader that records the keys it was asked for.
    final class Preferences {
        let stored: [String: String]
        private(set) var asked: [String] = []
        init(_ stored: [String: String]) { self.stored = stored }
        func read(_ key: String) -> String? {
            asked.append(key)
            return stored[key]
        }
    }

    // MARK: - Core Image's effective value

    @Test func theEnvironmentAloneEnablesIt() {
        let preferences = Preferences([:])
        let setting = CoreImageDiagnostics.setting(environment: ["CI_PRINT_TREE": Self.dump], preference: preferences.read)
        #expect(setting == .init(value: Self.dump, source: .environment))
        #expect(!setting.isOff)
        #expect(preferences.asked.isEmpty, "a value in the environment is used without reading preferences")
    }

    @Test func theStoredPreferenceAppliesOnlyWhenTheEnvironmentIsSilent() {
        let preferences = Preferences(["CI_PRINT_TREE": Self.dump])
        let setting = CoreImageDiagnostics.setting(environment: [:], preference: preferences.read)
        #expect(setting == .init(value: Self.dump, source: .preferences))
        #expect(!setting.isOff)
        #expect(preferences.asked == ["CI_PRINT_TREE"])
    }

    @Test func aProcessZeroWinsOverAStoredPreference() {
        let preferences = Preferences(["CI_PRINT_TREE": Self.dump])
        let setting = CoreImageDiagnostics.setting(environment: ["CI_PRINT_TREE": "0"], preference: preferences.read)
        #expect(setting == .init(value: "0", source: .environment))
        #expect(setting.isOff)
        #expect(preferences.asked.isEmpty)
        // Both set to dump: the environment's is the one used.
        let both = CoreImageDiagnostics.setting(environment: ["CI_PRINT_TREE": "1 dump-inputs"], preference: preferences.read)
        #expect(both == .init(value: "1 dump-inputs", source: .environment))
        #expect(!both.isOff)
    }

    @Test func neitherSetIsNotOff() {
        let setting = CoreImageDiagnostics.setting(environment: [:], preference: Self.noPreference)
        #expect(setting == .init(value: nil, source: nil))
        #expect(!setting.isOff, "unset means the override did not hold")
        for value in ["", " 0", "00", "false", "1"] {
            #expect(!CoreImageDiagnostics.setting(environment: ["CI_PRINT_TREE": value],
                                                  preference: Self.noPreference).isOff, "\(value)")
        }
    }

    // MARK: - Core Image's and ImageIO's other settings

    /// Every setting checked: the ones held at `0` and the ones that must not
    /// be stored are distinct, and a path or directory (where `0` would be a
    /// file name) is never held at `0`.
    @Test func everySettingIsPinnedOrRefusedWhenStored() {
        let pinned = Set(CoreImageDiagnostics.pinnedKeys)
        let unpinned = Set(CoreImageDiagnostics.unpinnedKeys)
        #expect(pinned.isDisjoint(with: unpinned))
        #expect(pinned.union(unpinned).allSatisfy(CoreImageDiagnostics.isSettingName))
        for key in ["CI_PRINT_TREE", "CI_PRINT_PROGRAM", "CI_PRINT_TIME", "CI_ENABLE_METAL_CAPTURE", "CI_NO_CM",
                    "CI_NO_RENDER", "IIO_SAVEINPUTDATA"] {
            #expect(pinned.contains(key), "\(key)")
        }
        for key in ["CI_SAVE_IMAGES", "CI_LOG_FILE", "CI_FILTERS_DIR", "CI_HARVEST_BIN_ARCHIVE_ABSOLUTE_PATH",
                    "CI_HARVEST_BIN_ARCHIVE_FOLDER_NAME", "CI_CCPORTRAIT_PATH", "CI_SDOF_LUT"] {
            #expect(unpinned.contains(key), "\(key)")
        }
    }

    @Test func violationsNameEveryLostPinUnpinnedVariableAndStoredSetting() {
        #expect(CoreImageDiagnostics.violations(in: Self.held, stored: []) == [])
        #expect(CoreImageDiagnostics.violations(in: Self.launchd, stored: []) == CoreImageDiagnostics.pinnedKeys.sorted())
        var changed = Self.held
        changed["CI_NO_RENDER"] = "1"
        changed["IIO_SAVEINPUTDATA"] = nil
        changed["CI_FILTERS_DIR"] = "/tmp/filters"
        changed["CI"] = "true"
        #expect(CoreImageDiagnostics.violations(in: changed, stored: ["CI_LOG_FILE", "CI_FILTERS_DIR"])
            == ["CI_FILTERS_DIR", "CI_LOG_FILE", "CI_NO_RENDER", "IIO_SAVEINPUTDATA"])
    }

    /// A stored setting is refused whether this macOS's list names it or only
    /// Core Image's or ImageIO's own preference file does; a pinned one is not.
    @Test func storedSettingsAreTheUnpinnedOnesFound() {
        let stored: Set<String> = ["CI_LOG_FILE", "CI_PRINT_TREE", "CI_FILTERS_DIR", "CI_NEW_SETTING", "IIO_NEW_SETTING"]
        let found = CoreImageDiagnostics.storedSettings(
            isStored: { stored.contains($0) },
            storedNames: { ["CI_NEW_SETTING", "IIO_NEW_SETTING", "CI_PRINT_TREE", "AppleLanguages"] })
        #expect(found == ["CI_FILTERS_DIR", "CI_LOG_FILE", "CI_NEW_SETTING", "IIO_NEW_SETTING"])
        #expect(CoreImageDiagnostics.storedSettings(isStored: { _ in false }, storedNames: { ["CI_NEW_SETTING"] }) == [])
    }

    /// Each request image is checked afresh, before ImageIO reads it, and
    /// refused as this Mac's state (retryable elsewhere); the answer names no
    /// setting.
    @Test func aRequestImageIsRefusedWhileADiagnosticIsOn() throws {
        func violations(_ environment: [String: String], preferences: [String: String] = [:],
                        stored: [String] = []) -> [String] {
            CoreImageDiagnostics.requestImageViolations(environment: environment, preference: Preferences(preferences).read,
                                                        stored: { stored })
        }
        #expect(violations(Self.held) == [])
        #expect(violations(Self.held, preferences: ["CI_PRINT_TREE": Self.dump]) == [], "the process's 0 wins")
        #expect(violations(Self.held, stored: ["CI_FILTERS_DIR"]) == ["CI_FILTERS_DIR"])
        var on = Self.held
        on["IIO_SAVEINPUTDATA"] = "1"
        on["CI_LOG_FILE"] = "/tmp/ci.log"
        #expect(violations(on) == ["CI_LOG_FILE", "IIO_SAVEINPUTDATA"])
        // A CI runner's own `CI_*` names are not Core Image's; they refuse nothing.
        #expect(violations(Self.held.merging(["CI_RESOURCE_SAMPLES": "/tmp/samples", "CI_ACTIONS_CACHE": "off"]) { _, new in new })
            == [])
        // Not pinned (a process that never ran `disableAtLaunch`): off unless something turns it on.
        #expect(violations(Self.launchd) == [])
        #expect(violations(Self.launchd, preferences: ["CI_PRINT_TREE": Self.dump, "CI_NO_RENDER": "0"]) == ["CI_PRINT_TREE"])
        try MediaIngest.requireImageDiagnosticsOff(violations: { [] })
        #expect(throws: MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable) {
            try MediaIngest.requireImageDiagnosticsOff(violations: { ["CI_LOG_FILE"] })
        }
        #expect(ProviderLoop.mapInferenceErrorToStatus(MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable) == 503)
        #expect(MultiModelBatchSchedulerEngineError.mediaMemoryUnavailable.errorDescription
            == "Media preparation is temporarily unavailable on this provider")
    }

    // MARK: - The allowlist

    @Test func launchdAndSessionVariablesAreKept() {
        var environment = Self.launchd
        environment.merge(["TERM": "xterm-256color", "PWD": "/Users/provider", "LC_CTYPE": "UTF-8",
                           "SSH_CONNECTION": "10.0.0.2 50000 10.0.0.3 22", "CLICOLOR": "0", "CI": "true",
                           "CI_PRINT_TREE": "0"]) { _, new in new }
        #expect(Self.disallowed(environment) == [])
    }

    @Test func diagnosticsLoaderAndUnknownVariablesAreRemoved() {
        var environment = Self.launchd
        let removed = [
            "CI_PRINT_PROGRAM", "CI_SAVE_IMAGES", "CI_LOG_FILE", "CI_ENABLE_METAL_CAPTURE", "CI_FILTERS_DIR",
            "CI_HARVEST_BIN_ARCHIVE_ABSOLUTE_PATH", "CI_NO_CM", "IIO_SAVEINPUTDATA", "IIO_DEBUG_METADATA",
            "MLX_METAL_GPU_ARCH", "GLM53_KDA_PIPELINED",
            "MTL_CAPTURE_ENABLED", "METAL_CAPTURE_ENABLED", "MTL_DEBUG_LAYER", "METAL_DEVICE_WRAPPER_TYPE",
            "MTL_SHADER_VALIDATION", "METAL_LOAD_INTERPOSER", "MLX_RESIDENCY_DEBUG", "MLX_CPU_CACHE_DIR",
            "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "MallocStackLogging", "NSZombieEnabled",
            "OBJC_DEBUG_POOL_ALLOCATION", "CFNETWORK_DIAGNOSTICS", "CFFIXED_USER_HOME", "SOME_OTHER_TOOL",
            "MLX_RING_VERBOSE", "MLX_DISABLE_COMPILE",
        ]
        for key in removed { environment[key] = "1" }
        #expect(Self.disallowed(environment) == removed.sorted())
    }

    /// Settings a foreground start reads after the scrub (media limits, memory
    /// caps, cluster files, SDK rollbacks) and the MLX settings the provider
    /// documents or forwards to its cluster workers.
    @Test func theProvidersOwnSettingsAreKept() {
        let kept = [
            "DARKBLOOM_MAX_IMAGE_MEGAPIXELS": "8", "DARKBLOOM_MEM_CAP_FRACTION": "0.7",
            "DARKBLOOM_CLUSTER_MEMBER_HEALTH_FILE": "/tmp/health", "DARKBLOOM_CLUSTER_HANDOFF_MODES": "1",
            "DARKBLOOM_NO_UPDATE_CHECK": "1", "DARKBLOOM_GPTOSS_FUSED_GATE_UP": "0", "DARKBLOOM_TTFT_TRACE": "1",
            "MLX_ENABLE_TF32": "0", "MLX_COMPILED_DECODE": "0", "MLX_QUANTIZED_CONSTANT_CACHE": "off",
            "MLX_GPTOSS_MXFP4_DECODE_FAST_TAIL": "1", "MLX_GPTOSS_MXFP4_PREFILL_TILE": "m32n32k32",
            "MLX_METAL_FAST_SYNCH": "1", "MLX_EAGER_FENCE_COMMIT": "0", "MLX_MAX_OPS_PER_BUFFER": "16",
            "MLX_MAX_MB_PER_BUFFER": "64",
        ]
        #expect(Self.disallowed(kept) == [])
    }

    /// A governed MLX setting is kept only at a value the LaunchAgent forwards:
    /// `MLX_ENABLE_TF32` at exactly `0` or `1`, never another spelling.
    @Test func tf32IsKeptOnlyAtItsForwardedValues() {
        let key = "MLX_ENABLE_TF32"
        #expect(LaunchAgent.passthroughGovernedKeys.contains(key))
        for value in ["0", "1"] {
            #expect(Self.disallowed([key: value]) == [], "\(value)")
        }
        for value in ["", "2", "true", "on", " 0", "0 "] {
            #expect(Self.disallowed([key: value]) == [key], "\(value)")
        }
    }

    @Test func coreImageAndImageIOSettingsAreKeptOnlyAtZero() {
        for key in CoreImageDiagnostics.pinnedKeys {
            for (value, kept) in [("0", true), (Self.dump, false), ("", false), ("1", false)] {
                #expect(Self.disallowed([key: value]) == (kept ? [] : [key]), "\(key)=\(value)")
            }
        }
        #expect(Self.disallowed(Self.pinned) == [])
    }

    /// A setting that writes request content is removed by a build that
    /// enforces the serving gate and kept for diagnosis by one that does not;
    /// in either, `env_scrubbed` is false while one is set.
    @Test func settingsThatWriteRequestContentAreRemovedWhereTheServingGateIsEnforced() {
        func disallowed(_ environment: [String: String], enforced: Bool) -> [String] {
            ServingProcessEnvironment.disallowedKeys(in: environment, injected: [], qwen4ResidencyProjected: false,
                                                     removesRequestData: enforced)
        }
        for key in ServingProcessEnvironment.requestDataKeys {
            let environment = Self.held.merging([key: "1"]) { _, new in new }
            #expect(disallowed(environment, enforced: true) == [key], "\(key)")
            #expect(disallowed(environment, enforced: false) == [], "\(key)")
            #expect(ServingProcessEnvironment.requestDataSettings(in: environment) == [key])
            #expect(!ServingProcessEnvironment.isScrubbed(environment: environment, overrideHeld: true, storedSettings: [],
                                                          injected: [], qwen4ResidencyProjected: false), "\(key)")
        }
        // Every one at once, through the launch scrub and the posture check, in each kind of build.
        #expect(Set(Self.requestContentSettings.keys) == ServingProcessEnvironment.requestDataKeys)
        let writers = Self.held.merging(Self.requestContentSettings) { _, new in new }
        for enforced in [true, false] {
            ServingProcessEnvironment.$removesRequestDataSettingsForTesting.withValue(enforced) {
                let fake = FakeVariables(writers)
                #expect(fake.scrubAtLaunch(), "enforced: \(enforced)")
                #expect(fake.values == (enforced ? Self.held : writers), "enforced: \(enforced)")
                #expect(fake.scrub(overrideApplied: true) == enforced, "enforced: \(enforced)")
            }
        }
    }

    /// Every setting that writes request content, each at a value that turns it on.
    static let requestContentSettings: [String: String] = [
        "DARKBLOOM_QWEN4_DUMP_DIR": "/private/tmp/requests", "DARKBLOOM_QWEN4_DUMP_STAGES": "0",
        "DARKBLOOM_QWEN4_MTP_ROUND_LOG": "1", "DARKBLOOM_DEBUG_LOCAL_ERRORS": "1",
        QwenResidentQualificationSwitches.batchLogitDirectoryEnvironmentName: "/private/tmp/requests",
        MiMoResidentRuntime.stepEvidenceEnvironmentName: "on",
    ]

    /// The cluster worker's two, as its runtime spells them.
    @Test func theClusterWorkersRequestContentSettingsAreListed() {
        #expect(ServingProcessEnvironment.requestDataKeys.isSuperset(of: [
            QwenResidentQualificationSwitches.batchLogitDirectoryEnvironmentName,
            MiMoResidentRuntime.stepEvidenceEnvironmentName,
        ]))
    }

    /// A cluster worker the provider starts never gets a setting that writes
    /// request content, even from an owner whose own environment holds every
    /// one: the owner builds the worker's environment from its plan.
    @Test func aClusterWorkersEnvironmentNeverCarriesASettingThatWritesRequestContent() throws {
        let shapes: [ClusterApprovalMacs.Shape] = [
            .pipeline, .qwen27TensorParallel(assistant: nil, lanes: 8), .gemma4TensorParallel(lanes: 8),
        ]
        for shape in shapes {
            let macs = try ClusterApprovalMacs(coordinatorURL: "ws://127.0.0.1:9/ws/provider", shape: shape)
            for mac in macs.macs {
                let plan = try DistributedInstalledPlan(saved: try macs.saved(mac), paths: mac.paths)
                let worker = plan.nativeEnvironment(matrix: URL(fileURLWithPath: "/fixture/matrix.json"),
                                                    ownerEnvironment: Self.requestContentSettings)
                #expect(!worker.isEmpty)
                #expect(ServingProcessEnvironment.requestDataSettings(in: worker) == [], "\(shape) rank \(mac.rank)")
            }
        }
    }

    /// The private MiMo image candidate's worker starts with qualification
    /// switches permitted, the flag being the candidate's opt-in; its runtime
    /// still refuses every switch that writes request content.
    @Test func theMiMoImageCandidateRefusesSettingsThatWriteRequestContent() throws {
        let image = ClusterMiMoImageCandidate.profileID
        // A text run, unprofiled or under its registered profile, keeps the pair check's diagnostics.
        let text = [nil] + MiMoRegisteredSpecification.all.map { Optional($0.profileID) }
        let switches = [MiMoResidentRuntime.stepEvidenceEnvironmentName,
                        QwenResidentQualificationSwitches.batchLogitDirectoryEnvironmentName]
        for name in switches {
            let environment = MiMoArithmeticEnvironment.requiredValues.merging([name: Self.requestContentSettings[name]!]) { $1 }
            #expect(throws: ProbeError.self, "\(name)") {
                try MiMoResidentAdmission.refuseRequestContentSwitches(runtimeProfile: image, environment: environment)
            }
            for profile in text {
                try MiMoResidentAdmission.refuseRequestContentSwitches(runtimeProfile: profile, environment: environment)
            }
        }
        try MiMoResidentAdmission.refuseRequestContentSwitches(runtimeProfile: image,
            environment: MiMoArithmeticEnvironment.requiredValues)
    }

    /// What the installed service carries, a foreground start keeps, under the
    /// same value rules (`LaunchAgent.passthroughEnvironment`).
    @Test func serviceSettingsAreKeptUnderTheirValueRules() {
        // An ordinary setting: kept when non-empty, as the plist would carry it.
        #expect(Self.disallowed(["DARKBLOOM_PREFIX_CACHE": "0"]) == [])
        #expect(Self.disallowed(["DARKBLOOM_PREFIX_CACHE": ""]) == ["DARKBLOOM_PREFIX_CACHE"])
        // An explicit empty value that has a meaning is kept.
        #expect(Self.disallowed(["DARKBLOOM_GEMMA4_NAX_ROW_MAP": ""]) == [])
        // The memory policy is kept at any value (the plist carries its canonical form).
        #expect(Self.disallowed([SystemMemory.availabilityEnvironmentKey: ""]) == [])
        // A reviewed Qwen4 kill switch only at a restoring value.
        #expect(Self.disallowed(["DARKBLOOM_QWEN4_MULTIROW": "0"]) == [])
        #expect(Self.disallowed(["DARKBLOOM_QWEN4_MULTIROW": "1"]) == ["DARKBLOOM_QWEN4_MULTIROW"])
        // The App Attest worker opt-in only at exactly 1.
        #expect(Self.disallowed(["DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION": "1"]) == [])
        #expect(Self.disallowed(["DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION": "yes"])
            == ["DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION"])
        // A Qwen4 network policy only at a value its parser accepts.
        #expect(Self.disallowed(["DARKBLOOM_QWEN4_CHIP_TIERS": "ultra"]) == [])
        #expect(Self.disallowed(["DARKBLOOM_QWEN4_CHIP_TIERS": "every-chip"]) == ["DARKBLOOM_QWEN4_CHIP_TIERS"])
    }

    /// Every reviewed Qwen4 kill switch still works in a serving process: its
    /// restoring value survives the launch scrub. The value that would only ask
    /// for a default doesn't, so it can't turn a path on for another chip.
    @Test func everyQwen4RestoringValueSurvivesTheLaunchScrub() {
        for entry in Qwen4KillSwitches.all {
            for value in entry.restoringValues {
                #expect(Self.disallowed([entry.key: value]) == [], "\(entry.key)=\(value)")
            }
        }
        for (key, restoring, other) in [
            ("DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS", "0", "1"),
            ("DARKBLOOM_QWEN4_MULTIROW_POSITIONS", "0", "1"),
            ("DARKBLOOM_QWEN4_MTP_IMAGE_ALONE", "1", "0"),
            ("DARKBLOOM_QWEN4_HC_PREFILL_DOWN_WIDE", "0", "1"),
            ("DARKBLOOM_QWEN4_SHARED_GATE_UP_WIDE", "0", "1"),
            ("DARKBLOOM_QWEN4_GDN_WIDE_GATED_NORM", "0", "1"),
        ] {
            #expect(Qwen4KillSwitches.byKey[key]?.restoringValues == [restoring], "\(key)")
            #expect(Self.disallowed([key: other]) == [key], "\(key)=\(other)")
        }
    }

    /// Values this process set itself are kept, with the markers that say so;
    /// an operator's value of the same key follows the service's rules instead.
    @Test func valuesTheProviderSetAreKept() {
        let gemma = [GemmaOptimizationEnvironment.prefillLayer18Key: "18",
                     GemmaOptimizationEnvironment.weightedUnsortKey: "1",
                     GemmaOptimizationEnvironment.safeR1Key: "trust"]
        #expect(Self.disallowed(gemma) == [])

        let injected = ["DARKBLOOM_GEMMA_SCHEMA_COERCION": "1", SDKFeatureDefaults.injectedMarkerKey: "DARKBLOOM_GEMMA_SCHEMA_COERCION"]
        #expect(ServingProcessEnvironment.disallowedKeys(in: injected, injected: ["DARKBLOOM_GEMMA_SCHEMA_COERCION"],
                                                  qwen4ResidencyProjected: false) == [])

        let residency = [Qwen4NgramResidency.environmentKey: "1", Qwen4NgramResidency.injectedMarkerKey: "1"]
        #expect(ServingProcessEnvironment.disallowedKeys(in: residency, injected: [], qwen4ResidencyProjected: true) == [])
        // Inherited from the darkbloom that started this one: the marker names the value, so a restarted
        // process still tells the projection from an operator's setting.
        #expect(ServingProcessEnvironment.disallowedKeys(in: residency, injected: [], qwen4ResidencyProjected: false) == [])
    }

    /// Network serving in a release build enforces memory residency
    /// (`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`) before the
    /// scrub: the values it set are kept, though that build forwards no residency;
    /// an operator's residency is not.
    @Test func enforcedMemoryResidencyIsKept() {
        let named = Qwen4NgramResidency.residencyEnvironmentKey
        let enforced = [named: Qwen4NgramResidency.memory.rawValue,
                        Qwen4NgramResidency.environmentKey: Qwen4NgramResidency.memory.switchValue,
                        Qwen4NgramResidency.injectedMarkerKey: Qwen4NgramResidency.memory.switchValue]
        #expect(ServingProcessEnvironment.disallowedKeys(in: enforced, injected: [], qwen4ResidencyProjected: true,
                                                         allowQwen4SSDOffload: false) == [])
        #expect(ServingProcessEnvironment.disallowedKeys(in: [named: "ssd"], injected: [], qwen4ResidencyProjected: false,
                                                         allowQwen4SSDOffload: false) == [named])
        #expect(ServingProcessEnvironment.disallowedKeys(in: [named: "ssd"], injected: [], qwen4ResidencyProjected: true,
                                                         allowQwen4SSDOffload: false) == [named])
    }

    /// A release build (one that enforces the serving gate) keeps no operator
    /// Qwen4 residency: the launch scrub removes both keys, the posture check
    /// still vouches for what is left, and the service plist carries neither.
    /// A debug build keeps and forwards both, as before.
    @Test func aReleaseBuildRemovesAndNeverForwardsAnOperatorsQwen4Residency() {
        let named = Qwen4NgramResidency.residencyEnvironmentKey, offload = Qwen4NgramResidency.environmentKey
        let residency = [named: Qwen4NgramResidency.ssd.rawValue, offload: "1"]
        let start = Self.held.merging(residency) { _, new in new }
        #expect(ServingProcessEnvironment.allowsQwen4SSDOffload == !ServiceLaunchCheck.enforcedInThisBuild)
        for allowed in [false, true] {
            ServingProcessEnvironment.$allowsQwen4SSDOffloadForTesting.withValue(allowed) {
                #expect(Self.disallowed(start) == (allowed ? [] : [named, offload].sorted()), "allowed: \(allowed)")
                let fake = FakeVariables(start)
                #expect(fake.scrubAtLaunch(), "allowed: \(allowed)")
                #expect(fake.values == (allowed ? start : Self.held), "allowed: \(allowed)")
                #expect(fake.scrub(overrideApplied: true), "allowed: \(allowed)")
            }
            let forwarded = LaunchAgent.passthroughEnvironment(
                from: residency, injected: [], qwen4ResidencyProjected: false, allowQwen4SSDOffload: allowed)
            #expect(forwarded == (allowed ? residency : [:]), "allowed: \(allowed)")
        }
    }

    /// `passthroughGovernedKeys` names every key the forwarder can carry, so
    /// none of them escapes its value rule as an ordinary setting.
    @Test func everyKeyTheForwarderCarriesIsGoverned() {
        let governed = LaunchAgent.passthroughGovernedKeys
        var carried: Set<String> = []
        for value in ["0", "1", "", "off", "on", "trust", "ultra", "free-only", "2"] {
            let environment = Dictionary(uniqueKeysWithValues: governed.map { ($0, value) })
            carried.formUnion(LaunchAgent.passthroughEnvironment(from: environment, injected: [],
                                                                 qwen4ResidencyProjected: false).keys)
        }
        #expect(carried.isSubset(of: governed))
        #expect(carried.count > 200, "the probe values reach most keys")
    }

    /// Every key a service plist may carry is one the serving process keeps.
    @Test func everyForwardedKeyIsKept() {
        let environment = Dictionary(LaunchAgent.passthroughEnvKeys.map { ($0, "0") }) { first, _ in first }
        let forwarded = LaunchAgent.passthroughEnvironment(from: environment, injected: [], qwen4ResidencyProjected: false)
        let disallowed = Set(Self.disallowed(environment))
        #expect(disallowed.isDisjoint(with: forwarded.keys))
        #expect(Set(environment.keys).subtracting(forwarded.keys) == disallowed)
    }

    // MARK: - The posture

    @Test func scrubbedWhenTheOverrideHeldAndNothingElseRemains() {
        #expect(ServingProcessEnvironment.isScrubbed(environment: Self.held, overrideHeld: true, storedSettings: [],
                                                     injected: [], qwen4ResidencyProjected: false))
        // A stored preference for a pinned setting is not one: the process's 0 takes precedence.
        #expect(CoreImageDiagnostics.storedSettings(isStored: { _ in true }, storedNames: { ["CI_PRINT_TREE"] })
            .allSatisfy { !CoreImageDiagnostics.pinnedKeys.contains($0) })
    }

    @Test func notScrubbedWhenTheOverrideFailedWasLostOrSomethingRemains() {
        func scrubbed(_ environment: [String: String], overrideHeld: Bool = true, stored: [String] = []) -> Bool {
            ServingProcessEnvironment.isScrubbed(environment: environment, overrideHeld: overrideHeld,
                                                 storedSettings: stored, injected: [], qwen4ResidencyProjected: false)
        }
        #expect(!scrubbed(Self.held, overrideHeld: false), "the override failed at launch")
        #expect(!scrubbed(Self.launchd), "the override was lost")
        for key in CoreImageDiagnostics.pinnedKeys {
            var lost = Self.held
            lost[key] = nil
            #expect(!scrubbed(lost), "\(key) lost")
        }
        var dumping = Self.held
        dumping["CI_PRINT_TREE"] = Self.dump
        #expect(!scrubbed(dumping), "the environment dumps")
        #expect(!scrubbed(Self.held, stored: ["CI_FILTERS_DIR"]), "a setting that cannot be pinned is stored")
        var leftOver = Self.held
        leftOver["MTL_CAPTURE_ENABLED"] = "1"
        #expect(!scrubbed(leftOver), "a disallowed variable remains")
        var unpinned = Self.held
        unpinned["CI_LOG_FILE"] = "/tmp/ci.log"
        #expect(!scrubbed(unpinned), "a Core Image setting that cannot be pinned is in the environment")
    }

    /// A dictionary-backed environment `scrubAtLaunch` and `scrub` read and change.
    final class FakeVariables {
        var values: [String: String]
        var unsetFails: Set<String> = []
        init(_ values: [String: String]) { self.values = values }

        var variables: ServingProcessEnvironment.Variables {
            ServingProcessEnvironment.Variables(
                read: { self.values },
                unset: { if !self.unsetFails.contains($0) { self.values[$0] = nil } },
                set: { self.values[$0] = $1 })
        }

        /// `scrub` over these values, with nothing this process set.
        func scrub(overrideApplied: Bool?, scrubbedAtLaunch: Bool? = true, stored: [String] = []) -> Bool {
            ServingProcessEnvironment.scrub(variables, scrubbedAtLaunch: scrubbedAtLaunch,
                                            overrideApplied: overrideApplied, storedSettings: stored,
                                            injected: [], qwen4ResidencyProjected: false)
        }

        /// `scrubAtLaunch` over these values, with nothing this process set.
        func scrubAtLaunch() -> Bool {
            ServingProcessEnvironment.scrubAtLaunch(variables, injected: [], qwen4ResidencyProjected: false)
        }
    }

    /// At launch, before MLX reads one, what serving does not use is removed:
    /// MLX's cached architecture override, model debugging switches and Core
    /// Image's unpinned settings among them.
    @Test func theLaunchScrubRemovesWhatServingDoesNotUse() {
        let start = Self.held.merging(["DARKBLOOM_PREFIX_CACHE": "0", "MLX_ENABLE_TF32": "1"]) { _, new in new }
        let fake = FakeVariables(start.merging(["MLX_METAL_GPU_ARCH": "applegpu_g17s", "GLM53_KDA_PIPELINED": "1",
                                                "CI_FILTERS_DIR": "/tmp/filters", "IIO_DEBUG_METADATA": "1",
                                                "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib"]) { _, new in new })
        #expect(fake.scrubAtLaunch())
        #expect(fake.values == start)
        let stuck = FakeVariables(start.merging(["MLX_METAL_GPU_ARCH": "applegpu_g17s"]) { _, new in new })
        stuck.unsetFails = ["MLX_METAL_GPU_ARCH"]
        #expect(!stuck.scrubAtLaunch(), "a variable that could not be removed")
    }

    /// `env_scrubbed` holds only for a process whose environment was scrubbed
    /// at launch, before MLX read it, and in which nothing that cannot be
    /// pinned is stored.
    @Test func scrubReportsFalseWithoutTheLaunchScrubOrWithAStoredSetting() {
        for scrubbedAtLaunch in [false, nil] as [Bool?] {
            #expect(!FakeVariables(Self.held).scrub(overrideApplied: true, scrubbedAtLaunch: scrubbedAtLaunch))
        }
        #expect(!FakeVariables(Self.held).scrub(overrideApplied: true, stored: ["CI_LOG_FILE"]))
        #expect(FakeVariables(Self.held).scrub(overrideApplied: true))
    }

    @Test func scrubRemovesWhatServingDoesNotUseAndReportsTrue() {
        var start = Self.held
        start["DARKBLOOM_PREFIX_CACHE"] = "0"
        let fake = FakeVariables(start.merging(["DYLD_INSERT_LIBRARIES": "/tmp/x.dylib", "CI_SAVE_IMAGES": "1",
                                                "MTL_CAPTURE_ENABLED": "1"]) { _, new in new })
        #expect(fake.scrub(overrideApplied: true))
        #expect(fake.values == start)
    }

    @Test func scrubRestoresALostOverrideButReportsFalse() {
        for (overrideApplied, printTree) in [(true, nil), (true, Self.dump), (false, "0"), (nil, "0")] as [(Bool?, String?)] {
            var start = Self.held
            start["CI_PRINT_TREE"] = printTree
            let fake = FakeVariables(start)
            #expect(!fake.scrub(overrideApplied: overrideApplied),
                    "\(String(describing: overrideApplied)), \(printTree ?? "unset")")
            #expect(fake.values["CI_PRINT_TREE"] == "0", "held at 0 for the rest of the process")
        }
    }

    @Test func scrubReportsFalseWhenAVariableCannotBeRemoved() {
        var start = Self.held
        start["MTL_CAPTURE_ENABLED"] = "1"
        let fake = FakeVariables(start)
        fake.unsetFails = ["MTL_CAPTURE_ENABLED"]
        #expect(!fake.scrub(overrideApplied: true))
    }

    // MARK: - Registration

    @Test func registrationWithoutAPostureDoesNotClaimAScrubbedEnvironment() {
        let fallback = CoordinatorClient.registrationPrivacyCapabilities(refreshed: nil, configured: nil,
                                                                         sipEnabled: { true })
        #expect(!fallback.envScrubbed)
        let configured = PrivacyCapabilities(textBackendInprocess: true, textProxyDisabled: true, sipEnabled: true,
                                             antiDebugEnabled: true, coreDumpsDisabled: true, envScrubbed: true)
        var refreshed = configured
        refreshed.secureBoot = "full"
        #expect(CoordinatorClient.registrationPrivacyCapabilities(refreshed: nil, configured: configured) == configured)
        #expect(CoordinatorClient.registrationPrivacyCapabilities(refreshed: refreshed, configured: configured) == refreshed)
        let unscrubbed = PrivacyCapabilities(textBackendInprocess: true, textProxyDisabled: true, sipEnabled: true,
                                             antiDebugEnabled: true, coreDumpsDisabled: true, envScrubbed: false)
        #expect(!CoordinatorClient.registrationPrivacyCapabilities(refreshed: unscrubbed, configured: configured).envScrubbed,
                "a refreshed posture's false is carried")
    }

    @Test func theServeLoopReportsThePostureItCollected() {
        // `registrationPrivacyCapabilities` (each registration and reconnection) carries the posture's value.
        for scrubbed in [true, false] {
            let posture = SecurityPosture(
                sipEnabled: true, rdmaDisabled: true, secureBootEnabled: true, authenticatedRootEnabled: true,
                hardenedRuntimeEnabled: true, antiDebugEnabled: true, coreDumpsDisabled: true, envScrubbed: scrubbed,
                bundleSignatureValid: true, binaryHash: "abc",
                bootSecurity: BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled))
            #expect(ProviderLoop.registrationPrivacyCapabilities(posture, servingVolume: .serve).envScrubbed == scrubbed)
        }
        #expect(!ProviderLoop.registrationPrivacyCapabilities(nil, servingVolume: .serve).envScrubbed)
    }

    // MARK: - A real render

    /// With the override in place, rendering an image through the SDK's
    /// shared `CIContext` (as the vision processors do) writes no file of
    /// this process's into the per-user temporary folder, where Core Image's
    /// diagnostic would write them.
    @Test func renderingWithTheOverrideWritesNoImages() throws {
        CoreImageDiagnostics.disableAtLaunch()
        #expect(CoreImageDiagnostics.violations(in: ProcessInfo.processInfo.environment, stored: []) == [])
        let folder = try #require(darwinUserTemporaryDirectory())
        func ownImages() throws -> Set<String> {
            let prefix = "\(getpid())_"
            return Set(try FileManager.default.contentsOfDirectory(atPath: folder)
                .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".png") })
        }
        let before = try ownImages()
        let width = 37, height = 29
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) { pixels[index * 4] = UInt8(index % 251) }
        let image = CIImage(bitmapData: Data(pixels), bytesPerRow: width * 4,
                            size: CGSize(width: width, height: height), format: .RGBA8,
                            colorSpace: CGColorSpaceCreateDeviceRGB())
            .transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        let array = MediaProcessing.asMLXArray(image)
        #expect(array.size > 0)
        #expect(try ownImages() == before)
    }

    /// With the override in place, decoding a request image as the provider
    /// does (ImageIO, then Core Image) saves no copy of it where ImageIO's
    /// `IIO_SAVEINPUTDATA` would.
    @Test func decodingWithTheOverrideSavesNoInput() throws {
        CoreImageDiagnostics.disableAtLaunch()
        #expect(ProcessInfo.processInfo.environment["IIO_SAVEINPUTDATA"] == "0")
        func ownCopies() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: "/private/tmp").filter { $0.hasPrefix("IIO-\(getpid())-") }
        }
        let before = try ownCopies()
        let width = 23, height = 17
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) { pixels[index * 4 + 1] = UInt8(index % 241) }
        let source = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, source, nil)
        #expect(CGImageDestinationFinalize(destination))
        let image = try MediaIngest.decodeImageData(png as Data)
        guard case .ciImage(let decoded) = image.source else { Issue.record("not a CIImage"); return }
        #expect(decoded.extent.size == CGSize(width: width, height: height))
        #expect(try ownCopies() == before)
    }
}

/// The per-user temporary directory as the system reports it
/// (`confstr(_CS_DARWIN_USER_TEMP_DIR)`), which does not read `TMPDIR`: where
/// Core Image's diagnostic would write. The provider no longer reads it, since
/// it creates MLX's Metal library from memory.
private func darwinUserTemporaryDirectory() -> String? {
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
    guard length > 1 else { return nil }
    var buffer = [CChar](repeating: 0, count: length)
    guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, length) == length else { return nil }
    return String(cString: buffer)
}
