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

    @Test func m5ProMaxUltraAddGemmaSwitches() {
        let scoped = ["DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA_LAYER_SUBMIT"]
        #expect(SDKFeatureDefaults.m5FusedDecode == scoped)
        #expect(SDKFeatureDefaults.m5UltraOnly.isEmpty)
        for key in scoped {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            // A default is only a kill switch if the installed service forwards `0`.
            #expect(LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
        }
        for chip in ["Apple M5 Ultra", "Apple M5 Max", "Apple M5 Pro"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
                == SDKFeatureDefaults.onByDefault + scoped, "\(chip)")
        }
        for chip in ["Apple M5", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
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

    @Test func nonM5ChildClearsInheritedM5FusedDecodeDefaults() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let parent = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [:])
        let maxDefaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max")
        let maxChild = SDKFeatureDefaults.plan(onByDefault: maxDefaults, environment: parent.set)
        #expect(maxChild.set[SDKFeatureDefaults.qwen4CohortRowsKey] == nil)
        #expect(maxChild.unset.isEmpty)
        let m4Defaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M4 Max")
        let m4Child = SDKFeatureDefaults.plan(onByDefault: m4Defaults, environment: parent.set)
        #expect(Set(m4Child.unset) == Set(SDKFeatureDefaults.gemmaFusedDecode))
    }

    @Test(arguments: ["Apple M5 Ultra", "Apple M5 Max", "Apple M5 Pro"])
    func theDefaultGemmaSwitchSetsTheMeasuredStrideAndZeroStillKillsIt(chip: String) {
        let gemma = MTPAcceptancePolicy.gemmaQATModelID, key = GemmaLayerSubmission.environmentKey
        let scoped = SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
        let defaults = SDKFeatureDefaults.projection(onByDefault: scoped, environment: [:])
        #expect(defaults[key] == "1")
        #expect(defaults["DARKBLOOM_GEMMA4_FUSED_NORMS"] == "1")
        #expect(GemmaLayerSubmission.decide(modelID: gemma, chipName: chip, environment: defaults).stride == 1)
        let killed = SDKFeatureDefaults.projection(onByDefault: scoped, environment: [key: "0"])
        #expect(killed[key] == nil)
        #expect(GemmaLayerSubmission.decide(modelID: gemma, chipName: chip, environment: [key: "0"]).stride == nil)
    }

    @Test func anOperatorValueStillWins() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        for key in SDKFeatureDefaults.gemmaFusedDecode {
            let plan = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [key: "0"])
            #expect(plan.set[key] == nil && !plan.injected.contains(key))
        }
    }
}
