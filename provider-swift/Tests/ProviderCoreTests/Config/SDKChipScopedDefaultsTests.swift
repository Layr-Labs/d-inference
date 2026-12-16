import Testing
@testable import ProviderCore

/// Chip-scoped SDK defaults, with an operator's value still winning.
@Suite("SDK chip-scoped defaults")
struct SDKChipScopedDefaultsTests {
    @Test func rowBlocksRollbackClearsOnlyAParentsMarkedDefault() {
        let key = "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS"
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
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
        let scoped = ["DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA_LAYER_SUBMIT"]
        #expect(SDKFeatureDefaults.m5UltraOnly == scoped)
        for key in scoped {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            // A default is only a kill switch if the installed service forwards `0`.
            #expect(LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
        }
        #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
            == SDKFeatureDefaults.onByDefault + scoped)
        for chip in ["Apple M5", "Apple M5 Pro", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip) == SDKFeatureDefaults.onByDefault, "\(chip)")
        }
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
        #expect(Set(defaults) == Set(SDKFeatureDefaults.onByDefault).union(expected))
        let parent = SDKFeatureDefaults.plan(onByDefault: defaults, environment: [:])
        let forwarded = LaunchAgent.passthroughEnvironment(from: parent.set, injected: [])
        let pro = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Pro")
        let child = SDKFeatureDefaults.plan(onByDefault: pro, environment: parent.set)
        #expect(Set(child.unset) == expected)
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
        #expect(child.unset == [GemmaLayerSubmission.environmentKey])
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
