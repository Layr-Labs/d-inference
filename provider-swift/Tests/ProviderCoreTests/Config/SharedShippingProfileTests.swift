// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// The Qwen4-35B-A3B profile in a process that serves other models too: every setting reaches the A3B alone, and
/// another family's slot is built from exactly the environment it has without the profile.
@Suite("Shared shipping profile")
struct SharedShippingProfileTests {
    private typealias Defaults = SDKFeatureDefaults
    static let a3b = Qwen4ModelIdentity.qwen4MoERegistryModelID
    static let flashNext = Qwen4ModelIdentity.registryModelID
    static let gemma = "gemma-4-26b-qat-4bit"
    static let installed = SDKFeatureDefaults.shippingProfiles["applegpu_g17d"] ?? [:]
    /// What a shared process gives the A3B for a key.
    static func sharedValue(_ key: String) -> String? {
        SDKFeatureDefaults.sharedShippingValues(environment: [:])[key] ?? installed[key]
    }
    static let start = ["/bin/darkbloom", "start", "--foreground"]
    static let both = start + ["--model", a3b, "--model", gemma]

    static func profile(
        _ arguments: [String] = both, saved: SDKFeatureDefaults.SavedServing = .init(),
        environment: [String: String] = [:], device: (String, String) = ("Apple M5 Ultra", "applegpu_g17d"),
        flashNextLoads: Bool = false, otherQwen4: Bool = false
    ) -> SDKFeatureDefaults.ShippingProfile? {
        SDKFeatureDefaults.shippingProfile(
            arguments: arguments, environment: environment, saved: { saved }, unprovenFlashNextLoads: flashNextLoads,
            servesOtherQwen4: { _ in otherQwen4 }, device: { (device.0, device.1) })
    }

    /// What a process that started with `environment` records and holds, for a chip's defaults.
    static func started(
        _ environment: [String: String] = [:], shared: Bool, onByDefault: [String]
    ) -> (environment: [String: String], applied: SDKFeatureDefaults.AppliedShippingProfile?) {
        let profile = shared ? profile(environment: environment) : nil
        let plan = SDKFeatureDefaults.plan(
            onByDefault: onByDefault, shippingProfile: profile?.settings ?? [:], environment: environment)
        var held = environment.merging(plan.set) { _, set in set }
        for key in plan.unset { held[key] = nil }
        return (held, profile.map {
            SDKFeatureDefaults.applied($0, changes: plan, environment: environment).profile
        })
    }

    @Test func everySettingHasOneScopeAndUnknownKeysStayOut() {
        let scopes = Dictionary(grouping: Self.installed.keys, by: Defaults.shippingScope)
        #expect(Set(scopes[.slot] ?? []) == Defaults.slotShippingKeys)
        #expect(Set(scopes[.engine] ?? []) == Defaults.engineShippingKeys)
        #expect(Set(scopes[.aloneOnly] ?? []) == Defaults.aloneOnlyShippingKeys)
        for key in scopes[.process] ?? [] {
            let shared = ["DARKBLOOM_CBV2_SHARED_INDEX_RAMP", "DARKBLOOM_CBV2_TOPK_ROWS", "DARKBLOOM_CBV2_FILTERED_DRAW"]
            #expect(key.contains("QWEN4_") || shared.contains(key), "\(key)")
        }
        // A setting added to the profile later reaches no shared process until it is given a scope.
        for key in ["MLX_NEW_SETTING", "DARKBLOOM_CBV2_NEW_SETTING", "DARKBLOOM_MTP_NEW_SETTING"] {
            #expect(Defaults.shippingScope(key) == .aloneOnly, "\(key)")
        }
        // Changes with the profile: a new Qwen4 setting is set for the process only if nothing else reads it.
        #expect(scopes[.process]?.count == 118)
        // Everything a refusal names as process-wide is out of the shared process's environment.
        for key in Defaults.processWideShippingKeys { #expect(Defaults.shippingScope(key) != .process, "\(key)") }
    }

    @Test func startsThatMayServeOtherModelsTakeTheSharedForm() throws {
        let shared = try #require(Self.profile())
        #expect(shared.isShared && shared.model == Self.a3b)
        #expect(shared.name == "Qwen4-35B-A3B beside other models, Apple M5 Ultra")
        #expect(shared.settings == Self.installed.filter { Defaults.shippingScope($0.key) == .process })
        #expect(shared.slotSettings.keys.sorted()
            == Defaults.slotShippingKeys.union(Defaults.engineShippingKeys).sorted())
        #expect(shared.slotSettings.allSatisfy { Self.sharedValue($0.key) == $0.value })
        // Only the step budget, the prompt chunk and the decode-only steps differ from the profile served alone.
        #expect(shared.slotSettings.filter { Self.installed[$0.key] != $0.value }
            == Defaults.sharedShippingValues(environment: [:]))
        let open: [[String]] = [Self.start, Self.start + ["--all"], ["/bin/darkbloom", "start", "--local", "--here"]]
        for arguments in open { #expect(Self.profile(arguments) == shared, "\(arguments)") }
        // Autopilot may place the A3B on a network start that names another model.
        let consent = SDKFeatureDefaults.SavedServing(autopilotConsent: true)
        #expect(Self.profile(Self.start + ["--model", Self.gemma], saved: consent) == shared)
        #expect(Self.profile(Self.start + ["--model", Self.a3b], saved: consent) == shared)
        #expect(Self.profile(Self.start, saved: .init(enabledModels: [Self.gemma, Self.a3b])) == shared)
        // Alone, the whole profile as before.
        let alone = try #require(Self.profile(Self.start + ["--model", Self.a3b]))
        #expect(!alone.isShared && alone.settings == Self.installed && alone.slotSettings.isEmpty)
    }

    @Test func otherStartsTakeNone() {
        #expect(Self.profile(Self.start + ["--model", Self.gemma, "--model", "qwen3.6-27b"]) == nil)
        #expect(Self.profile(["/bin/darkbloom", "start", "--model", Self.a3b, "--model", Self.gemma]) == nil,
                "a start that installs a service serves nothing itself")
        #expect(Self.profile(Self.both + ["--cluster-member"]) == nil)
        #expect(Self.profile(["/bin/darkbloom", "benchmark", "--model", Self.a3b]) == nil)
        #expect(Self.profile(environment: [Defaults.shippingProfileKey: "0"]) == nil)
        #expect(Self.profile(environment: ["DARKBLOOM_QWEN4_KERNEL_PROFILE": "P1"]) == nil)
        #expect(Self.profile(otherQwen4: true) == nil)
        // Every model on this Mac is checked where the start may take in one it does not name: a saved Autopilot set
        // can hold a cached model the ordinary selection leaves out.
        func asked(_ arguments: [String], consent: Bool = false) -> [String]? {
            var names: [String]?
            _ = SDKFeatureDefaults.shippingProfile(
                arguments: arguments, environment: [:], saved: { .init(autopilotConsent: consent) },
                unprovenFlashNextLoads: false, servesOtherQwen4: { names = $0; return false },
                device: { ("Apple M5 Ultra", "applegpu_g17d") })
            return names
        }
        #expect(asked(Self.both) == [Self.a3b, Self.gemma])
        #expect(asked(Self.both, consent: true) == [] && asked(Self.start) == [])
        #expect(asked(Self.start + ["--model", Self.a3b]) == nil)
        // Where a Flash-Next that is not proven under the settings could load, now or later, none is applied: a
        // shared process never refuses a model.
        for arguments in [Self.both, Self.start, Self.both + ["--model", Self.flashNext]] {
            #expect(Self.profile(arguments, flashNextLoads: true) == nil, "\(arguments)")
        }
        // Flash-Next is a companion, so neither its switch nor a debug build, which always loads it, costs the A3B
        // its settings.
        #expect(Defaults.shippingProfileCompanions == [.flashNext])
        #expect(!Defaults.unprovenFlashNextLoads)
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            for offered in [false, true] {
                FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: 512, offered: offered)) {
                    #expect(FlashNextLoadRefusal.blocks(Self.flashNext) == !offered)
                    #expect(!Defaults.unprovenFlashNextLoads, "offered \(offered)")
                }
            }
        }
        // Neither question is asked of the A3B served alone.
        #expect(Self.profile(Self.start + ["--model", Self.a3b], flashNextLoads: true, otherQwen4: true)?.settings
            == Self.installed)
    }

    @Test func anM5MaxTakesItsSettingsWithoutRefusingAModel() throws {
        let max = ("Apple M5 Max", "applegpu_g17s")
        let settings = Defaults.m5MaxSettings
        for arguments in [Self.both, Self.start, Self.start + ["--model", Self.a3b]] {
            let profile = try #require(Self.profile(arguments, device: max))
            #expect(profile.isShared, "\(arguments)")
            #expect(profile.settings.merging(profile.slotSettings) { $1 } == settings)
            #expect(Self.profile(arguments, environment: [Defaults.m5MaxProfileKey: "0"], device: max) == nil)
            #expect(Self.profile(arguments, environment: [Defaults.shippingProfileKey: "0"], device: max) == nil)
            #expect(Self.profile(arguments, environment: [Defaults.m5MaxProfileKey: "1"], device: max) == profile)
            // Its slot takes none of the M5 Ultra's scheduling, the hold span included.
            let applied = Defaults.AppliedShippingProfile(
                name: "", model: Self.a3b, settings: profile.settings, slotSettings: profile.slotSettings, isShared: true)
            let slot = Defaults.slotEnvironment(
                [Defaults.sharedHoldSpanKey: "4096"], modelID: Self.a3b, modelType: "qwen4_moe",
                applied: applied, onByDefault: [])
            #expect(slot[Defaults.sharedHoldSpanKey] == nil && Set(slot.keys).isDisjoint(with: Defaults.slotShippingKeys))
            #expect(EngineV2Factory.qwen4DecodeHoldSpan(modelType: "qwen4_moe", environment: slot) == nil)
        }
        #expect(Self.profile(Self.start + ["--model", Self.a3b], device: max)?.name == "Qwen4-35B-A3B, Apple M5 Max")
        // M5 Ultra values, without the ones that reach other models or change the chunks and with them answers.
        #expect(settings.allSatisfy { Self.installed[$0.key] == $0.value })
        #expect(settings.keys.allSatisfy { Defaults.shippingScope($0) != .aloneOnly })
        #expect(Set(settings.keys).isDisjoint(with: Defaults.m5MaxLeftOutKeys))
        #expect(settings[EngineV2Factory.qwen4A3BStripeKey] == nil)
        // Not measured on an M5 Max.
        #expect(settings["DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS"] == nil)
        // The switch changes no other chip.
        let off = [Defaults.m5MaxProfileKey: "0"]
        #expect(Self.profile(environment: off) == Self.profile())
        #expect(Self.profile(device: ("Apple M4 Max", "applegpu_g16s")) == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: off, injected: []) == off)
    }

    @Test func aLocalQwen4CheckpointOfAnotherNameTakesNone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shared-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func add(_ id: String, _ config: String, weights: Bool = true) throws {
            let model = root.appendingPathComponent("models--" + id.replacingOccurrences(of: "/", with: "--"))
            let snapshot = model.appendingPathComponent("snapshots/one")
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: model.appendingPathComponent("refs"), withIntermediateDirectories: true)
            try Data("one".utf8).write(to: model.appendingPathComponent("refs/main"))
            try Data(config.utf8).write(to: snapshot.appendingPathComponent("config.json"))
            if weights { try Data([1]).write(to: snapshot.appendingPathComponent("model.safetensors")) }
        }
        func other(_ named: [String]) -> Bool {
            Defaults.servesOtherQwen4(named: named, cacheDirectory: root.path, environment: [:])
        }
        #expect(!other([]), "no cache folder yet")
        try add(Self.a3b, #"{"model_type": "qwen4_moe"}"#)
        try add(Self.gemma, #"{"model_type": "gemma4"}"#)
        for leftover in ["someone/leftover", "mlx-community/leftover"] {
            try add(leftover, #"{"model_type": "qwen4_moe"}"#, weights: false)
        }
        #expect(!other([]) && !other([Self.a3b, Self.gemma, "someone/not-downloaded"]))
        try add("someone/my-tune", #"{"model_type": "qwen4_moe"}"#)
        #expect(other([]) && other([Self.a3b, "someone/my-tune"]))
        #expect(!other([Self.a3b, Self.gemma]), "present, not served")
        // One whose type cannot be read keeps the defaults too.
        try add("someone/unreadable", "not json")
        #expect(other(["someone/unreadable"]))
    }

    // MARK: - Other models run as they do now

    /// Every chip's defaults, an operator's own settings and a parent's marked ones: another family's slot, and the
    /// environment its cache identity records, are what they are without the profile.
    @Test(arguments: ["Apple M5 Ultra", "Apple M5 Max", "Apple M4 Max"])
    func anotherFamilysSlotIsBuiltAsWithoutTheProfile(chip: String) throws {
        let onByDefault = Defaults.chipScopedOnByDefault(chipName: chip)
        let environments: [[String: String]] = [
            [:], ["PATH": "/usr/bin", "DARKBLOOM_CBV2_STEP_TOKENS": "4096"],
            ["DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE": "0", "MLX_ENABLE_TF32": "1", "DARKBLOOM_PREFIX_CACHE": "0"],
            Self.installed.merging([Defaults.injectedMarkerKey: Self.installed.keys.sorted().joined(separator: ",")]) { $1 },
        ]
        for environment in environments {
            let now = Self.started(environment, shared: false, onByDefault: onByDefault)
            let shared = Self.started(environment, shared: true, onByDefault: onByDefault)
            #expect(shared.environment != now.environment)
            for (id, type) in [(Self.gemma, "gemma4"), ("qwen3.6-27b", "qwen3_5"), ("glm", "glm5_next"), ("x", nil),
                               (Self.a3b, "gemma4"), (Self.a3b, Defaults.otherFamilyType)] {
                let slot = Defaults.slotEnvironment(
                    shared.environment, modelID: id, modelType: type, applied: shared.applied, onByDefault: onByDefault)
                #expect(slot == now.environment, "\(id) \(slot.filter { now.environment[$0.key] != $0.value })")
                #expect(Defaults.slotEnvironment(slot, modelID: id, modelType: type, applied: shared.applied,
                                                 onByDefault: onByDefault) == slot, "applied once or twice")
                #expect(try Self.cacheIdentities(slot) == Self.cacheIdentities(now.environment))
                var config = CBv2MTPConfig()
                #expect(Defaults.applySharedProfile(to: &config, modelID: id, modelType: type, applied: shared.applied) == nil)
                #expect(config.countsPlainEmissions == nil && config.defersRecurrentCommits == nil)
            }
            #expect(EngineV2Factory.maxConcurrentPartialPrefills(environment: shared.environment)
                == EngineV2Factory.maxConcurrentPartialPrefills(environment: now.environment))
        }
        // The saved-cache identity does move with a setting left in, which is what the slot's environment prevents.
        let now = try Self.cacheIdentities(Self.started(shared: false, onByDefault: []).environment)
        let shared = try Self.cacheIdentities(Self.started(shared: true, onByDefault: []).environment)
        #expect(shared[0] != now[0] && shared[1] != now[1])
    }

    /// What binds a slot's saved prefix cache: attention blocks and complete checkpoints.
    private static func cacheIdentities(_ environment: [String: String]) throws -> [String] {
        let hash = String(repeating: "a", count: 64)
        let complete = try #require(PrefixCachePolicy.completeCheckpointIdentity(
            modelAggregateHash: hash, promptContractID: hash, binaryHash: hash, loadedMetallibHash: hash,
            osVersion: "fixture", mtpConfig: .init(), assistantCodecID: nil, environment: environment,
            processEnvironment: environment))
        return [PrefixCachePolicy.attentionCheckpointEpoch(
            layout: "l", environment: environment, processEnvironment: environment), complete.numericsFingerprint]
    }

    /// Every cache identity reads the process's environment as its slot sees it.
    @Test func noCacheIdentityReadsTheProcessEnvironmentItself() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProviderCore")
        var callers = 0
        for case let file as URL in try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("PrefixCachePolicy.completeCheckpointIdentity(")
                || text.contains("PrefixCachePolicy.attentionCheckpointEpoch(") else { continue }
            callers += 1
            #expect(!text.contains("processEnvironment: ProcessInfo.processInfo.environment"), "\(file.lastPathComponent)")
        }
        #expect(callers >= 4)
    }

    /// A child or re-exec of a process that served the A3B alone, which holds every setting marked as built in.
    @Test func aSharedProcessStartedFromAnExclusiveOneDecidesAgain() throws {
        var parent = Self.installed
        parent[Defaults.injectedMarkerKey] = Self.installed.keys.sorted().joined(separator: ",")
        let fresh = Self.started(shared: true, onByDefault: []), child = Self.started(parent, shared: true, onByDefault: [])
        #expect(child.environment == fresh.environment && child.applied == fresh.applied)
        #expect(Self.started(parent, shared: false, onByDefault: []).environment.isEmpty)
        // An operator's value the parent never marked stays, for the A3B too.
        parent["DARKBLOOM_CBV2_STEP_TOKENS"] = "2048"
        parent[Defaults.injectedMarkerKey] = Self.installed.keys.filter { $0 != "DARKBLOOM_CBV2_STEP_TOKENS" }.sorted()
            .joined(separator: ",")
        let kept = Self.started(parent, shared: true, onByDefault: [])
        #expect(kept.environment["DARKBLOOM_CBV2_STEP_TOKENS"] == "2048")
        #expect(kept.applied?.slotSettings["DARKBLOOM_CBV2_STEP_TOKENS"] == nil)
        #expect(kept.applied?.slotSettings.count == 6)
    }

    @Test func onlyTheA3BsSlotAndEngineTakeItsSettings() throws {
        let shared = Self.started(shared: true, onByDefault: [])
        for id in [Self.a3b, Qwen4ModelIdentity.qwen4MoEArtifactModelID] {
            let slot = Defaults.slotEnvironment(
                shared.environment, modelID: id, modelType: "qwen4_moe", applied: shared.applied, onByDefault: [])
            for key in Self.installed.keys {
                let scope = Defaults.shippingScope(key)
                #expect(slot[key] == ([.process, .slot].contains(scope) ? Self.sharedValue(key) : nil), "\(key)")
            }
            #expect(EngineV2Factory.maxConcurrentPartialPrefills(environment: slot) == 3)
            #expect(!EngineV2Factory.prefillDeadlineProjectionSupported(environment: slot))
            #expect(EngineV2Factory.stepTokenBudget(abovePlainChunk: 512, environment: slot)
                == Int(try #require(Self.sharedValue(EngineV2Factory.stepTokenBudgetKey))))
            // Built in, not an operator's tuning: the slot keeps reviewed profiles.
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(slot, modelType: "qwen4_moe", injected: []))
            var config = CBv2MTPConfig()
            let line = try #require(Defaults.applySharedProfile(
                to: &config, modelID: id, modelType: "qwen4_moe", applied: shared.applied))
            #expect(config.countsPlainEmissions == true && config.defersRecurrentCommits == true)
            #expect(line.contains("DARKBLOOM_CBV2_STEP_TOKENS=") && line.contains("DARKBLOOM_CBV2_MTP_ACCOUNTING=1"))
            #expect(!line.contains(Defaults.sharedHoldSpanKey))
            let withSpan = Defaults.applySharedProfile(
                to: &config, modelID: id, modelType: "qwen4_moe", environment: slot, applied: shared.applied)
            #expect(withSpan?.contains(Defaults.sharedHoldSpanKey + "=4096") == true)
        }
        // A companion shares the process settings and takes none of the A3B's own.
        #expect(Defaults.slotEnvironment(shared.environment, modelID: Self.flashNext, modelType: "qwen4_exp",
                                         applied: shared.applied, onByDefault: []) == shared.environment)
        // Alone or without a profile, a slot's environment is the process's.
        let alone = Defaults.AppliedShippingProfile(name: "", model: Self.a3b, settings: Self.installed)
        for applied in [alone, nil] {
            #expect(Defaults.slotEnvironment(Self.installed, modelID: Self.gemma, modelType: "gemma4",
                                             applied: applied, onByDefault: []) == Self.installed)
            var config = CBv2MTPConfig()
            #expect(Defaults.applySharedProfile(to: &config, modelID: Self.a3b, modelType: nil, applied: applied) == nil)
        }
    }

    @Test func operatorValuesWinForTheA3BToo() {
        let kept = ["DARKBLOOM_CBV2_STEP_TOKENS": "2048", "DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT": "0"]
        let shared = Self.started(kept, shared: true, onByDefault: [])
        let slot = Defaults.slotEnvironment(
            shared.environment, modelID: Self.a3b, modelType: "qwen4_moe", applied: shared.applied, onByDefault: [])
        #expect(slot["DARKBLOOM_CBV2_STEP_TOKENS"] == "2048")
        #expect(slot["DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS"] == "3")
        var config = CBv2MTPConfig()
        _ = Defaults.applySharedProfile(to: &config, modelID: Self.a3b, modelType: "qwen4_moe", applied: shared.applied)
        #expect(config.defersRecurrentCommits == nil, "the SDK reads the operator's process switch")
    }

    /// Beside other models on an M5 Ultra with enough memory the A3B holds standing wired residency unless the operator turns it off.
    @Test func theA3BHoldsItsMemoryResidentBesideOtherModels() {
        let key = Qwen4WiredResidency.environmentKey
        func held(_ environment: [String: String], _ memory: UInt64 = 256,
                  applied: Defaults.AppliedShippingProfile?) -> Bool {
            let slot = Defaults.slotEnvironment(
                environment, modelID: Self.a3b, modelType: "qwen4_moe", applied: applied, onByDefault: [],
                physicalMemory: memory << 30)
            return Qwen4WiredResidency.isEnabled(modelType: "qwen4_moe", environment: slot)
        }
        for value in [nil, "", "1", "on", "0", "off", "false", "no"] {
            let set = value.map { [key: $0] } ?? [:]
            let process = Self.started(set, shared: true, onByDefault: [])
            let expected = !["0", "off", "false", "no"].contains(value)
            #expect(held(process.environment, applied: process.applied) == expected, "\(value ?? "unset")")
            // Another model's slot sees what the process was started with.
            let gemma = Defaults.slotEnvironment(
                process.environment, modelID: Self.gemma, modelType: "gemma4", applied: process.applied, onByDefault: [])
            #expect(gemma[key] == value)
            if let value, !value.isEmpty {
                #expect(LaunchAgent.passthroughEnvironment(from: [key: value], qwen4ResidencyProjected: false)[key] == value)
            }
        }
        // Served alone (its wired limit does this), on an M5 Max and without a profile it stays an opt-in.
        let alone = Defaults.AppliedShippingProfile(name: "", model: Self.a3b, settings: Self.installed)
        let max = Defaults.AppliedShippingProfile(name: "", model: Self.a3b, settings: [:], isShared: true)
        let ultra = Self.started([:], shared: true, onByDefault: [])
        for memory in [36, 96, 128, 192, 255, 256, 512] as [UInt64] {
            for applied in [alone, max, nil] {
                #expect(!held([:], memory, applied: applied) && held([key: "1"], memory, applied: applied))
            }
            // An M5 Ultra with less memory leaves it to the owner's other programs.
            #expect(held(ultra.environment, memory, applied: ultra.applied) == (memory >= 256), "\(memory) GB")
            #expect(held(ultra.environment.merging([key: "1"]) { $1 }, memory, applied: ultra.applied))
            #expect(!held(ultra.environment.merging([key: "0"]) { $1 }, memory, applied: ultra.applied))
        }
    }

    /// `DARKBLOOM_QWEN4_SHARED_HOLD_SPAN` sets the A3B's decode-only steps beside other models and nothing else.
    @Test func theHoldSpanReachesTheA3BAloneAndOnlyBesideOtherModels() {
        let key = Defaults.sharedHoldSpanKey
        func slots(_ environment: [String: String]) -> (a3b: [String: String], gemma: [String: String]) {
            let process = Self.started(environment, shared: true, onByDefault: [])
            func slot(_ id: String, _ type: String) -> [String: String] {
                Defaults.slotEnvironment(
                    process.environment, modelID: id, modelType: type, applied: process.applied, onByDefault: [])
            }
            return (slot(Self.a3b, "qwen4_moe"), slot(Self.gemma, "gemma4"))
        }
        let unset = slots([:])
        for value in ["2048", "4096", "", "0", "1", "8192", " 2048", "x"] {
            let set = slots([key: value]), expected = value == "2048" ? 2_048 : 4_096
            #expect(EngineV2Factory.qwen4DecodeHoldSpan(modelType: "qwen4_moe_text", environment: set.a3b) == expected, "\(value)")
            #expect(set.a3b.filter { $0.key != key } == unset.a3b.filter { $0.key != key }, "\(value)")
            // The slot Gemma's scheduler, saved prompts and reviewed profile are decided from is the same.
            #expect(set.gemma == unset.gemma && set.gemma[key] == nil, "\(value)")
            for slot in [set.a3b, set.gemma] {
                #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(slot, modelType: nil, injected: []))
            }
            // Building a slot's parts from its own environment keeps the value.
            let process = Self.started([key: value], shared: true, onByDefault: [])
            #expect(Defaults.slotEnvironment(
                set.a3b, modelID: Self.a3b, modelType: "qwen4_moe", applied: process.applied, onByDefault: []) == set.a3b)
            let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value], qwen4ResidencyProjected: false)
            #expect(forwarded[key] == (Defaults.sharedHoldSpanValues.contains(value) ? value : nil), "\(value)")
        }
        // Served alone, without a profile, or on an M5 Max, no slot sees it: a step follows every chunk.
        let alone = Defaults.AppliedShippingProfile(name: "", model: Self.a3b, settings: Self.installed)
        let max = Defaults.AppliedShippingProfile(name: "", model: Self.a3b, settings: [:], isShared: true)
        for applied in [alone, max, nil] {
            for (id, type) in [(Self.a3b, "qwen4_moe"), (Self.gemma, "gemma4")] {
                let slot = Defaults.slotEnvironment(
                    [key: "4096"], modelID: id, modelType: type, applied: applied, onByDefault: [])
                #expect(slot.isEmpty, "\(id)")
                #expect(EngineV2Factory.qwen4DecodeHoldSpan(modelType: type, environment: slot) == nil)
            }
        }
        #expect(EngineV2Factory.qwen4DecodeHoldSpan(modelType: "qwen4_exp", environment: [key: "4096"]) == nil)
    }

    /// `DARKBLOOM_QWEN4_SHARED_STEP_TOKENS` sets the A3B's step budget beside other models and nothing else.
    @Test func theSharedStepBudgetReachesTheA3BAlone() {
        let key = Defaults.sharedStepTokensKey, own = "DARKBLOOM_CBV2_STEP_TOKENS"
        func slots(_ environment: [String: String]) -> (a3b: [String: String], gemma: [String: String]) {
            let process = Self.started(environment, shared: true, onByDefault: [])
            func slot(_ id: String, _ type: String) -> [String: String] {
                Defaults.slotEnvironment(
                    process.environment, modelID: id, modelType: type, applied: process.applied, onByDefault: [])
            }
            return (slot(Self.a3b, "qwen4_moe"), slot(Self.gemma, "gemma4"))
        }
        let unset = slots([:])
        let chunk = EngineV2Factory.qwen4A3BStripeKey
        for value in ["2112", "4096", "4160", "6208", "", "0", "2048", " 6208", "x"] {
            let set = slots([key: value]), expected = ["2112", "4160", "6208"].contains(value) ? value : "4096"
            #expect(set.a3b[chunk] == (["4096", "4160"].contains(expected) ? "4096" : "2048"), "\(value)")
            #expect(set.a3b[own] == expected, "\(value)")
            #expect(EngineV2Factory.stepTokenBudget(abovePlainChunk: 512, environment: set.a3b) == Int(expected), "\(value)")
            #expect(set.a3b.filter { ![own, chunk].contains($0.key) }
                == unset.a3b.filter { ![own, chunk].contains($0.key) }, "\(value)")
            // Gemma's slot, which its scheduler, saved prompts and reviewed profile are decided from, is the same.
            #expect(set.gemma == unset.gemma && set.gemma[own] == nil && set.gemma[key] == nil, "\(value)")
            for slot in [set.a3b, set.gemma] {
                #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(slot, modelType: nil, injected: []))
            }
            let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value], qwen4ResidencyProjected: false)
            #expect(forwarded[key] == (Defaults.sharedStepTokensValues.contains(value) ? value : nil), "\(value)")
        }
        // The way back gives the A3B every value the profile has for it served alone, but for its decode-only steps.
        let back = slots([key: "6208"]).a3b
        for name in Defaults.slotShippingKeys where name != EngineV2Factory.qwen4DecodeStepsKey {
            #expect(back[name] == Self.installed[name], "\(name)")
        }
        #expect(back[EngineV2Factory.qwen4DecodeStepsKey] == "1")
        // Served alone, the model keeps the profile's budget, and no slot sees the switch.
        let alone = Self.profile(Self.start + ["--model", Self.a3b], environment: [key: "2112"])
        #expect(alone?.settings == Self.installed && alone?.slotSettings.isEmpty == true)
        // An M5 Max has no step budget of its own, with its settings on or off.
        for asked in ["0", "1"] {
            let max = Self.profile(
                environment: [Defaults.m5MaxProfileKey: asked, key: "2112"], device: ("Apple M5 Max", "applegpu_g17s"))
            #expect(max?.slotSettings[own] == nil && max?.settings[own] == nil, "\(asked)")
        }
        #expect(Defaults.slotEnvironment([key: "2112"], modelID: Self.gemma, modelType: "gemma4", applied: nil, onByDefault: []).isEmpty)
    }

    /// Decode-only steps after a prompt chunk: two where an M5 Ultra serves the A3B alone, one beside other models, and
    /// the code default, one per 4,096-token chunk, on an M5 Max, as in 0.11.0.
    @Test func decodeOnlyStepsFollowWhatTheProcessServes() throws {
        let key = EngineV2Factory.qwen4DecodeStepsKey
        func steps(_ environment: [String: String]) -> Int {
            EngineV2Factory.qwen4DecodeStepsBetweenChunks(modelType: "qwen4_moe_text", environment: environment)
        }
        func slot(_ profile: Defaults.ShippingProfile, _ operatorValues: [String: String] = [:]) -> [String: String] {
            let plan = Defaults.plan(onByDefault: [], shippingProfile: profile.settings, environment: operatorValues)
            let held = operatorValues.merging(plan.set) { _, set in set }
            let applied = Defaults.applied(profile, changes: plan, environment: operatorValues).profile
            return Defaults.slotEnvironment(
                held, modelID: Self.a3b, modelType: "qwen4_moe", applied: applied, onByDefault: [])
        }
        let alone = try #require(Self.profile(Self.start + ["--model", Self.a3b]))
        #expect(alone.settings[key] == "2" && steps(slot(alone)) == 2)
        let shared = try #require(Self.profile())
        for budget in [nil, "2112", "6208"] as [String?] {
            let profile = try #require(Self.profile(environment: budget.map { [Defaults.sharedStepTokensKey: $0] } ?? [:]))
            #expect(profile.slotSettings[key] == "1" && steps(slot(profile)) == 1)
            #expect(EngineV2Factory.qwen4DecodeHoldSpan(modelType: "qwen4_moe_text", environment: slot(profile)) == 4_096)
        }
        for own in ["0", "1", "2", "3"] {
            #expect(steps(slot(shared, [key: own])) == Int(own), "an operator's \(own) wins beside other models")
            #expect(steps(slot(alone, [key: own])) == Int(own), "an operator's \(own) wins alone")
        }
        // An M5 Max, with its settings on or off, has none of its own.
        for asked in ["0", "1"] {
            let max = Self.profile(
                environment: [Defaults.m5MaxProfileKey: asked], device: ("Apple M5 Max", "applegpu_g17s"))
            #expect(max?.settings[key] == nil && max?.slotSettings[key] == nil, "\(asked)")
        }
        #expect(steps([:]) == 1)
    }

    // MARK: - Loading

    @Test func aSharedProcessRefusesNoModel() throws {
        let applied = try #require(Self.started(shared: true, onByDefault: []).applied)
        #expect(!applied.limitsLoads)
        for id in [Self.gemma, Self.a3b, Self.flashNext, "someone/my-tune"] {
            #expect(Defaults.shippingProfileRefusal(loading: [id], applied: applied) == nil, "\(id)")
        }
    }

    @Test func autopilotMayPlaceOtherModelsOnASharedProcess() async throws {
        let loop = try await autopilotTestLoop(enabled: true)
        await loop.setAppliedShippingProfileForTesting(Self.started(shared: true, onByDefault: []).applied)
        #expect(await loop.autopilotPlannable)
        #expect(await loop.shippingProfileRefusal(loading: [Self.gemma]) == nil)
    }

    /// `apply` in a child process: what the process holds, records and prints.
    @Test func applySetsOnlyTheQwen4SettingsInTheProcess() async {
        await #expect(processExitsWith: .success) {
            setenv("DARKBLOOM_CBV2_STEP_TOKENS", "4096", 1)
            let profile = SharedShippingProfileTests.profile()
            SDKFeatureDefaults.apply(
                onByDefault: [], environment: ProcessInfo.processInfo.environment, shippingProfile: profile)
            let environment = ProcessInfo.processInfo.environment
            for (key, value) in SharedShippingProfileTests.installed where key != "DARKBLOOM_CBV2_STEP_TOKENS" {
                let isProcess = SDKFeatureDefaults.shippingScope(key) == .process
                #expect(environment[key] == (isProcess ? value : nil), "\(key)")
            }
            #expect(environment["DARKBLOOM_CBV2_STEP_TOKENS"] == "4096")
            let applied = SDKFeatureDefaults.appliedProfile
            #expect(applied?.isShared == true && applied?.limitsLoads == false)
            #expect(applied?.slotSettings["DARKBLOOM_CBV2_STEP_TOKENS"] == nil)
            #expect(applied?.slotSettings["DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS"] == "3")
            #expect(SDKFeatureDefaults.appliedShippingProfileLine?
                .hasSuffix("1 left to operator values (DARKBLOOM_CBV2_STEP_TOKENS)") == true)
            // Never written into the service plist.
            let forwarded = LaunchAgent.passthroughEnvironment(from: environment, qwen4ResidencyProjected: false)
            #expect(Set(forwarded.keys).isDisjoint(with: profile?.settings.keys.map { $0 } ?? []))
        }
    }
}
