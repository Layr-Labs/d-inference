import Testing
@testable import ProviderCore

/// Chip-scoped SDK defaults, with an operator's value still winning.
@Suite("SDK chip-scoped defaults")
struct SDKChipScopedDefaultsTests {
    @Test func shippingProfilesRequireSingleQualifiedModelAndMatchedDevice() {
        #expect(!SDKFeatureDefaults.inklingBoundedPrefillDefault)
        let key = "DARKBLOOM_QWEN4_KERNEL_PROFILE"
        let option = "DARKBLOOM_QWEN4_FAIR_TAIL_TRIO"
        let args = ["darkbloom", "start", "--foreground", "--model", "qwen4-35b-a3b"]
        let profiles = ["applegpu_g17d": [key: "P3", option: "1"], "applegpu_g17s": [key: "P1"]]
        // What process start applies: the matching profile, less the keys the operator set.
        func defaults(_ arguments: [String], _ env: [String: String] = [:],
                      _ name: String = "Apple M5 Ultra", _ arch: String = "applegpu_g17d") -> [String: String] {
            let profile = SDKFeatureDefaults.shippingProfile(arguments: arguments, environment: env,
                profiles: profiles, unprovenFlashNextLoads: false, device: { (name, arch) })
            return SDKFeatureDefaults.plan(onByDefault: [], shippingProfile: profile?.settings ?? [:], environment: env)
                .set.filter { $0.key != SDKFeatureDefaults.injectedMarkerKey }
        }
        #expect(defaults(args) == profiles["applegpu_g17d"])
        #expect(defaults(args, [:], "Apple M5 Max", "applegpu_g17s") == profiles["applegpu_g17s"])
        #expect(defaults(args, [:], "Apple M5 Max").isEmpty)
        #expect(defaults(args, [:], "Apple M5 Ultra", "applegpu_g17s").isEmpty)
        #expect(defaults(args + ["--model", "other"]) == profiles["applegpu_g17d"], "the shared form: Qwen4 settings only")
        #expect(defaults(args + ["--distributed"]).isEmpty)
        #expect(defaults(args + ["--cluster-member=true"]).isEmpty)
        #expect(defaults(Array(args.dropLast()) + ["qwen3.8-flash-next"]).isEmpty)
        #expect(defaults(Array(args.dropLast())).isEmpty)
        for raw in ["", "0", "P2"] { #expect(defaults(args, [key: raw]).isEmpty) }
        #expect(defaults(args, [option: "0"]) == [key: "P3"])
    }

    @Test("Qwen4-35B-A3B on an M5 Ultra applies the measured profile at start; the plist forwards only operator settings")
    func qwen4A3BUltraProfile() throws {
        let args = ["darkbloom", "start", "--foreground", "--model", "qwen4-35b-a3b"]
        let settings = SDKFeatureDefaults.qwen4A3BUltraSettings
        let installed = Dictionary(uniqueKeysWithValues: settings.map { ($0.key, $0.value) })
        let rollbacks = Dictionary(uniqueKeysWithValues: settings.map { ($0.key, $0.rollback) })
        #expect(settings.count == 133)
        #expect(Set(settings.map(\.key)).count == settings.count)
        #expect(SDKFeatureDefaults.shippingProfiles["applegpu_g17d"] == installed)
        #expect(SDKFeatureDefaults.shippingProfiles["applegpu_g17s"] == SDKFeatureDefaults.m5MaxSettings)
        // The measurement's cache-off arm does not become a serving default.
        #expect(installed["DARKBLOOM_PREFIX_CACHE"] == nil)
        #expect(installed["DARKBLOOM_PREFIX_CACHE_MEMORY"] == nil)
        #expect(installed["DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL"] == "1")
        #expect(rollbacks["DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL"] == "0")
        #expect(installed["DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS"] == "3")
        #expect(installed["DARKBLOOM_CBV2_STEP_TOKENS"] == "6208")
        #expect(installed[EngineV2Factory.qwen4A3BStripeKey] == "2048")
        #expect(installed["DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE"] == "1")
        #expect(installed["DARKBLOOM_QWEN4_QSA_B3_K_FIRST"] == "1")
        #expect(rollbacks["DARKBLOOM_QWEN4_QSA_B3_K_FIRST"] == "0")
        #expect(installed["DARKBLOOM_MTP_DEFER_RECURRENT_COMMIT"] == "1")
        #expect(installed["DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS"] == "1")
        #expect(rollbacks["DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS"] == "0")
        // The copy head and the n-gram table residency keep the SDK defaults.
        #expect(installed["DARKBLOOM_QWEN4_MTP_COPY_HEAD_WAIT"] == nil)
        #expect(installed[Qwen4NgramResidency.residencyEnvironmentKey] == nil)
        #expect(installed[Qwen4NgramResidency.environmentKey] == nil)
        // Rollbacks that restore the SDK's unset path (exact-`1` reader), turn
        // every reader off (readers disagree on unset), or keep the code default grid.
        #expect(rollbacks["DARKBLOOM_QWEN4_HC_PREFILL_NAX"] == "0")
        #expect(rollbacks["DARKBLOOM_QWEN4_EXACT_SHARED_GATE"] == "0")
        #expect(rollbacks[EngineV2Factory.qwen4A3BStripeKey] == "4096")

        // What process start applies on `device`: the profile less the keys the operator set.
        func profile(_ environment: [String: String], _ device: (String, String)) -> [String: String] {
            let found = SDKFeatureDefaults.shippingProfile(
                arguments: args, environment: environment, device: { (device.0, device.1) })
            return SDKFeatureDefaults.plan(onByDefault: [], shippingProfile: found?.settings ?? [:],
                                           environment: environment)
                .set.filter { $0.key != SDKFeatureDefaults.injectedMarkerKey }
        }
        func forwarded(_ environment: [String: String]) -> [String: String] {
            LaunchAgent.passthroughEnvironment(from: environment, injected: [], qwen4ResidencyProjected: false)
        }
        let ultra = ("Apple M5 Ultra", "applegpu_g17d")
        #expect(profile([:], ultra) == installed)
        #expect(profile([:], ("Apple M5 Max", "applegpu_g17s"))
            == SDKFeatureDefaults.m5MaxSettings.filter { SDKFeatureDefaults.shippingScope($0.key) == .process })
        #expect(profile([:], ("Apple M4 Max", "applegpu_g16s")).isEmpty)

        // The service plist carries operator settings only, never the profile,
        // even from a process that applied it (the marker names its keys).
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label, programArguments: args,
            logPath: "/tmp/shipping-profile-test.log", environment: [:])
        #expect((plist["EnvironmentVariables"] as? [String: String] ?? [:]).isEmpty)
        let applied = SDKFeatureDefaults.plan(
            onByDefault: [], shippingProfile: installed, environment: ["DARKBLOOM_PREFIX_CACHE": "0"]).set
        let appliedPlist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label, programArguments: args, logPath: "/tmp/shipping-profile-test.log",
            environment: applied.merging(["DARKBLOOM_PREFIX_CACHE": "0"]) { _, operatorValue in operatorValue })
        #expect(appliedPlist["EnvironmentVariables"] as? [String: String] == ["DARKBLOOM_PREFIX_CACHE": "0"])
        // Every rollback that differs from its value reaches an installed service.
        let changed = rollbacks.filter { $0.value != installed[$0.key] }
        #expect(forwarded(changed) == changed)
        for setting in settings {
            #expect(LaunchAgentForwardingRegistry.entry(for: setting.key)?.destination == .providerService,
                "\(setting.key)")
            // Any operator value, the rollback included, replaces only that key;
            // an empty one is unset, as the LaunchAgent drops it.
            var others = installed
            others[setting.key] = nil
            for value in [setting.value, setting.rollback, "garbage"] {
                #expect(profile([setting.key: value], ultra) == others, "\(setting.key)=\(value)")
            }
            #expect(profile([setting.key: ""], ultra) == installed, "\(setting.key)")
            if setting.rollback != setting.value {
                #expect(forwarded([setting.key: setting.rollback]) == [setting.key: setting.rollback],
                    "\(setting.key)")
            }
            // Operator input carrying the profile's value persists only where the
            // key's own rule already forwarded it: a kill switch stays
            // restore-only and a key only the profile uses forwards its rollback.
            let expected: String?
            if let kill = Qwen4KillSwitches.byKey[setting.key] {
                expected = kill.restores(setting.value) ? setting.value : nil
            } else if LaunchAgentForwardingRegistry.shippingProfileRules[setting.key] != nil {
                expected = setting.value == setting.rollback ? setting.value : nil
            } else {
                expected = setting.value
            }
            #expect(forwarded([setting.key: setting.value])[setting.key] == expected, "\(setting.key)")
        }
        // A kernel profile, as before, keeps every shipping setting out.
        #expect(profile(["DARKBLOOM_QWEN4_KERNEL_PROFILE": "P1"], ultra).isEmpty)
    }

    @Test("K-first engages under the Ultra profile: wide selector exactly 1, no long-context stack, no block bitmap")
    func kFirstPrerequisitesHoldUnderTheUltraProfileAndChipDefaults() {
        let kFirst = "DARKBLOOM_QWEN4_QSA_B3_K_FIRST"
        let wide = "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE"
        let blockers = ["DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK", "DARKBLOOM_QWEN4_QSA_BLOCK_BITMAP"]
        let profile = SDKFeatureDefaults.shippingProfiles["applegpu_g17d"] ?? [:]
        let applied = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra"),
            shippingProfile: profile, environment: [:]).set
        #expect(applied[kFirst] == "1")
        #expect(applied[wide] == "1")
        for key in blockers {
            #expect(applied[key] == nil, "\(key)")
            #expect(profile[key] == nil, "\(key)")
            #expect(!SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            #expect(!SDKFeatureDefaults.shippingProfileKeys.contains(key), "\(key)")
            for chip in ["Apple M5 Ultra", "Apple M5 Max", "Apple M5"] {
                #expect(!SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip).contains(key), "\(key) \(chip)")
            }
        }
        // The rollback leaves key-major scores off and reaches an installed service.
        #expect(SDKFeatureDefaults.plan(shippingProfile: profile, environment: [kFirst: "0"]).set[kFirst] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [kFirst: "0"], injected: [])[kFirst] == "0")
    }

    @Test func rowBlocksRollbackClearsOnlyAParentsMarkedDefault() {
        // In a build without the default: every chip has it on since 0.11.3.
        let key = "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS"
        let ultra = SDKFeatureDefaults.onByDefault
        #expect(!SDKFeatureDefaults.m5UltraOnly.contains(key))
        #expect(SDKFeatureDefaults.injectableKeys.contains(key))
        let parent = [SDKFeatureDefaults.injectedMarkerKey: key, key: "1"]
        let plan = SDKFeatureDefaults.plan(onByDefault: ultra, environment: parent)
        #expect(plan.unset.contains(key) && plan.set[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: parent, injected: [])[key] == nil)
        for operatorValue in ["0", "1"] {
            let manual = [key: operatorValue]
            let override = SDKFeatureDefaults.plan(onByDefault: ultra, environment: manual)
            #expect(override.set[key] == nil && !override.unset.contains(key))
            #expect(LaunchAgent.passthroughEnvironment(from: manual, injected: [])[key] == operatorValue)
        }
    }

    @Test func ultraKeepsBothGemmaDefaultsAndOlderChipsKeepGlobalDefaults() {
        let scoped = ["DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA_LAYER_SUBMIT", "DARKBLOOM_GEMMA4_NAX_GROUP32",
                      "DARKBLOOM_INKLING2_PREP_ANY_LENGTH", "DARKBLOOM_PREFIX_CACHE_SSD_FAST_PLANES",
                      "DARKBLOOM_STARTUP_EARLY_READ", "DARKBLOOM_STARTUP_MANY_READERS",
                      "DARKBLOOM_START_READ_ONCE", "DARKBLOOM_START_LIST_WITH_READ", "DARKBLOOM_START_MODEL_BY_MODEL",
                      "DARKBLOOM_STARTUP_WEIGHTS_IN_PLACE", "DARKBLOOM_KNOWN_WEIGHT_FILES",
                      "DARKBLOOM_FAST_TOKENIZER_JSON"]
        #expect(SDKFeatureDefaults.m5UltraOnly == scoped)
        for key in scoped {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            // A default is only a kill switch if the installed service forwards `0`.
            #expect(LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
        }
        #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
            == SDKFeatureDefaults.onByDefault + scoped + SDKFeatureDefaults.inklingDrafterKeys)
        let measuring = SDKFeatureDefaults.inklingOnOtherChips
            .filter { !SDKFeatureDefaults.inklingFixedCount.contains($0) }
        for chip in ["Apple M5", "Apple M5 Pro"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
                == SDKFeatureDefaults.onByDefault + measuring, "\(chip)")
        }
        for chip in ["Apple M3 Max", "Apple M4 Max", "Unknown"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
                == SDKFeatureDefaults.onByDefault + measuring + SDKFeatureDefaults.inklingBeforeM5, "\(chip)")
        }
    }

    /// A start reads its models sooner on an M5 Ultra only. Every other chip leaves it out and clears what an M5
    /// Ultra's parent process passed on; an operator's value wins everywhere, and the emergency off leaves it out.
    @Test(arguments: SDKFeatureDefaults.startupReadsSooner + SDKFeatureDefaults.startupReadsOnce)
    func aStartReadsSoonerOnAnM5UltraOnly(_ key: String) {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let parent = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [:])
        #expect(parent.set[key] == "1")
        #expect(SDKFeatureDefaults.fasterIn0113.contains(key))
        #expect(!SDKFeatureDefaults.leavingOut(ultra, in: [SDKFeatureDefaults.faster0113Key: "0"]).contains(key))
        for own in ["0", "9"] {
            #expect(SDKFeatureDefaults.plan(onByDefault: ultra, environment: [key: own]).set[key] == nil)
        }
        for chip in [
            "Apple M5 Max", "Apple M5 Pro", "Apple M5", "Apple M4 Max", "Apple M4 Pro", "Apple M4", "Apple M3 Ultra",
            "Apple M3 Max", "Apple M2 Ultra", "Apple M2 Max", "Apple M1 Ultra", "Apple M1", "Unknown",
        ] {
            let list = SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
            #expect(!list.contains(key), "\(chip)")
            #expect(SDKFeatureDefaults.plan(onByDefault: list, environment: [:]).set[key] == nil, "\(chip)")
            #expect(SDKFeatureDefaults.plan(onByDefault: list, environment: parent.set).unset.contains(key), "\(chip)")
        }
    }

    /// The readers of a start take what an M5 Ultra's start sets, in the terminal and in the installed service, and
    /// each `0` and the emergency off reach them there. A switch that needs another one is off with it.
    @Test func aStartReadsOnceOnAnM5UltraAndEachPartHasItsWayBack() {
        let once = StartupReadOnce.environmentKey, list = RegistrationRead.environmentKey
        let each = StartupModelReads.environmentKey, inPlace = StartupWeightReading.weightsInPlaceKey
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        for installed in [false, true] {
            func on(_ own: [String: String]) -> [Bool] {
                let given = installed ? LaunchAgent.passthroughEnvironment(from: own, injected: []) : own
                let start = given.merging(SDKFeatureDefaults.plan(onByDefault: ultra, environment: given).set) { $1 }
                return [
                    StartupReadOnce.isOn(environment: start), RegistrationRead.isOn(environment: start),
                    StartupModelReads.isOn(environment: start), start[inPlace] == "1",
                    start[KnownWeightFiles.environmentKey] == "1", start[FastTokenizerJSON.environmentKey] == "1",
                ]
            }
            #expect(on([:]) == [true, true, true, true, true, true])
            #expect(on([once: "0"]) == [false, false, false, true, true, true])
            #expect(on([list: "0"]) == [true, false, false, true, true, true])
            #expect(on([each: "0"]) == [true, true, false, true, true, true])
            #expect(on([inPlace: "0"]) == [true, true, true, false, true, true])
            #expect(on([KnownWeightFiles.environmentKey: "0"]) == [true, true, true, true, false, true])
            #expect(on([FastTokenizerJSON.environmentKey: "0"]) == [true, true, true, true, true, false])
            #expect(!on([SDKFeatureDefaults.faster0113Key: "0"]).contains(true))
            #expect(on([SDKFeatureDefaults.faster0113Key: "0", once: "1"]) == [true, false, false, false, false, false])
        }
    }

    @Test func anM3UltrasListReachesNoOtherChip() {
        let key = "DARKBLOOM_TEST_M3_ULTRA_SWITCH"
        func on(_ chip: String) -> [String] {
            SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip, m3Ultra: [key])
        }
        #expect(on("Apple M3 Ultra") == SDKFeatureDefaults.onByDefault + [key] + SDKFeatureDefaults.inklingDrafterKeys
            + SDKFeatureDefaults.inklingBeforeM5)
        for chip in ["Apple M5 Ultra", "Apple M5 Max", "Apple M4 Max", "Apple M3 Max", "Apple M3", "Unknown"] {
            #expect(!on(chip).contains(key), "\(chip)")
        }
        #expect(SDKFeatureDefaults.m3UltraOnly == ["DARKBLOOM_INKLING2_CERTIFIED_BAN"])
    }

    /// Inkling 2's small output head beside a banned token acts only with a fixed draft count: it is on by default on an
    /// M3 Ultra and an M5 Max, not on an M5 Ultra, whose kernel list was recorded without it. An operator's value arrives, from a terminal and in the installed service, the
    /// emergency off leaves it out, an M5 Ultra clears what another chip's parent process passed on, and the start line
    /// names it with its value.
    @Test func inklingsBannedTokenHeadIsOnWithAFixedDraftCountOnly() throws {
        let key = "DARKBLOOM_INKLING2_CERTIFIED_BAN", ultra = "Apple M3 Ultra"
        #expect(SDKFeatureDefaults.injectableKeys.contains(key) && SDKFeatureDefaults.fasterIn0113.contains(key))
        for installed in [false, true] {
            func read(_ values: [String: String], _ chip: String = ultra) -> String? {
                InklingDrafterDefaultsTests.started(values, chip: chip, installed: installed)[key]
            }
            #expect(read([:]) == "1")
            #expect(read([key: "0"]) == "0")
            #expect(read([SDKFeatureDefaults.faster0113Key: "0"]) == nil)
            #expect(read([SDKFeatureDefaults.faster0113Key: "0", key: "1"]) == "1")
            #expect(read([:], "Apple M5 Max") == "1")
            for chip in [
                "Apple M5 Pro", "Apple M5", "Apple M4 Max", "Apple M3 Max", "Apple M3", "Apple M2 Ultra", "Unknown",
            ] {
                #expect(read([:], chip) == nil, "\(chip)")
                #expect(read([key: "1"], chip) == "1", "\(chip)")
            }
            #expect(read([:], "Apple M5 Ultra") == nil)
            #expect(read([key: "1"], "Apple M5 Ultra") == "1")
        }
        let parent = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: ultra), environment: [:])
        let child = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra"), environment: parent.set)
        #expect(child.unset.contains(key))
        let line = try #require(SDKFeatureDefaults.summary(environment: [key: "1"], injected: [key]))
        #expect(line.contains("\(key)=1"))
    }

    @Test(arguments: ["Apple M5 Max", "Apple M5 Ultra"])
    func qwen4CohortRollbackClearsOnlyAParentsMarkedDefault(chip: String) {
        let key = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"
        let defaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
        #expect(!defaults.contains(key))
        #expect(SDKFeatureDefaults.injectableKeys.contains(key))
        // Fresh process: no chip-scoped cohort cap is injected.
        let fresh = SDKFeatureDefaults.plan(onByDefault: defaults, environment: [:])
        #expect(fresh.set[key] == nil && !fresh.injected.contains(key))
        // Child of a 0.10.26 parent carrying the marked `=2` default strips it.
        let parent = [SDKFeatureDefaults.injectedMarkerKey: key, key: "2"]
        let child = SDKFeatureDefaults.plan(onByDefault: defaults, environment: parent)
        #expect(child.unset.contains(key) && child.set[key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: parent, injected: [])[key] == nil)
        // A stale marker cannot suppress a value the operator subsequently changed.
        for value in ["4", "5"] {
            let changed = [SDKFeatureDefaults.injectedMarkerKey: key, key: value]
            #expect(!SDKFeatureDefaults.plan(onByDefault: defaults, environment: changed).unset.contains(key))
            #expect(LaunchAgent.passthroughEnvironment(from: changed, injected: [])[key] == value)
        }
        // Explicit operator overrides (`2`, `4`, `5`) win and are forwarded by the service.
        for value in ["0", "1", "2", "3", "4", "5", "6", " 4 ", "invalid"] {
            let manual = [key: value]
            let override = SDKFeatureDefaults.plan(onByDefault: defaults, environment: manual)
            #expect(override.set[key] == nil && !override.unset.contains(key))
            #expect(LaunchAgent.passthroughEnvironment(from: manual, injected: [])[key]
                == (["2", "4", "5"].contains(value) ? value : nil), "\(key)=\(value)")
        }
    }

    @Test func maxDefaultsAndServiceRollbacks() {
        let expected = Set(["DARKBLOOM_GEMMA4_FUSED_NORMS",
            "DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH", "DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH",
            "DARKBLOOM_QWEN4_QSA_SELECTOR_V2", "DARKBLOOM_QWEN4_QSA_GATHER_V2",
            "DARKBLOOM_QWEN4_MIRROR_BOUNDED", "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH"])
        let defaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max")
        #expect(Set(defaults)
            == Set(SDKFeatureDefaults.onByDefault).union(expected).union(SDKFeatureDefaults.inklingOnOtherChips))
        let parent = SDKFeatureDefaults.plan(onByDefault: defaults, environment: [:])
        let forwarded = LaunchAgent.passthroughEnvironment(from: parent.set, injected: [])
        let pro = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Pro")
        let child = SDKFeatureDefaults.plan(onByDefault: pro, environment: parent.set)
        #expect(Set(child.unset) == expected.union(SDKFeatureDefaults.inklingFixedCount))
        for key in expected {
            #expect(parent.set[key] == "1" && forwarded[key] == nil, "\(key)")
            for word in ["0", "off", "false", "no"] {
                let manual = [key: word]
                let service = LaunchAgent.passthroughEnvironment(from: manual, injected: [])
                #expect(service[key] == word, "\(key)")
                for environment in [manual, service] {
                    let plan = SDKFeatureDefaults.plan(onByDefault: defaults, environment: environment)
                    #expect(plan.set[key] == nil && !plan.unset.contains(key), "\(key)")
                }
            }
        }
    }

    @Test func maxChildClearsInheritedUltraOnlyDefaults() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let parent = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [:])
        let maxDefaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max")
        let child = SDKFeatureDefaults.plan(onByDefault: maxDefaults, environment: parent.set)
        #expect(child.set[SDKFeatureDefaults.qwen4CohortRowsKey] == nil)
        // The Max keeps one of the Ultra's Gemma switches and clears all the others.
        #expect(Set(child.unset) == Set(SDKFeatureDefaults.m5UltraOnly + SDKFeatureDefaults.inklingDrafterKeys)
            .subtracting(maxDefaults))
        #expect(child.unset.contains(GemmaLayerSubmission.environmentKey)
            && child.unset.contains(SDKFeatureDefaults.gemmaGroup32Experts))
    }

    @Test func fastRestorePlanesAreOnOnM5UltraAndZeroRollsThemBack() {
        let key = SDKFeatureDefaults.fastRestorePlanes
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let plan = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [:])
        #expect(SSDPrefixCachePolicy.fastPlanes(environment: plan.set))
        #expect(LaunchAgent.passthroughEnvironment(from: plan.set)[key] == nil)
        for word in ["0", "off", "false", "no"] {
            let service = LaunchAgent.passthroughEnvironment(from: [key: word], injected: [])
            #expect(service[key] == word)
            #expect(SDKFeatureDefaults.plan(onByDefault: ultra, environment: service).set[key] == nil)
            #expect(!SSDPrefixCachePolicy.fastPlanes(environment: service))
        }
        #expect(SDKFeatureDefaults.fasterIn0113.contains(key))
        #expect(!SDKFeatureDefaults.leavingOut(ultra, in: [SDKFeatureDefaults.faster0113Key: "0"]).contains(key))
        let other = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max"), environment: [:])
        #expect(!SSDPrefixCachePolicy.fastPlanes(environment: other.set))
    }

    @Test func theDefaultGemmaSwitchSetsTheMeasuredStrideAndZeroStillKillsIt() {
        let gemma = MTPAcceptancePolicy.gemmaQATModelID, key = GemmaLayerSubmission.environmentKey
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let defaults = SDKFeatureDefaults.projection(onByDefault: ultra, environment: [:])
        #expect(defaults[key] == "1")
        #expect(defaults["DARKBLOOM_GEMMA4_FUSED_NORMS"] == "1")
        #expect(GemmaLayerSubmission.decide(modelID: gemma, chipName: "Apple M5 Ultra", environment: defaults).stride == 1)
        let killed = SDKFeatureDefaults.projection(onByDefault: ultra, environment: [key: "0"])
        #expect(killed[key] == nil)
        #expect(GemmaLayerSubmission.decide(modelID: gemma, chipName: "Apple M5 Ultra", environment: [key: "0"]).stride == nil)
    }

    @Test func anOperatorValueStillWins() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        for key in SDKFeatureDefaults.gemmaFusedDecode {
            let plan = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [key: "0"])
            #expect(plan.set[key] == nil && !plan.injected.contains(key))
        }
    }
}
