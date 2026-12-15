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

    @Test func onlyM5UltraAddsGemmaSwitchesToTheSharedQwen4Default() {
        let scoped = ["DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA_LAYER_SUBMIT"]
        #expect(SDKFeatureDefaults.m5UltraOnly == scoped)
        for key in scoped {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            // A default is only a kill switch if the installed service forwards `0`.
            #expect(LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
        }
        #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
            == SDKFeatureDefaults.onByDefault + scoped + [SDKFeatureDefaults.qwen4CohortRowsKey])
        #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max")
            == SDKFeatureDefaults.onByDefault + [SDKFeatureDefaults.qwen4CohortRowsKey])
        for chip in ["Apple M5", "Apple M5 Pro", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip) == SDKFeatureDefaults.onByDefault, "\(chip)")
        }
    }

    @Test(arguments: ["Apple M5 Max", "Apple M5 Ultra"])
    func qwen4DraftsOnlySoloWithoutPersistingTheThreshold(chip: String) {
        let key = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"
        let defaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip)
        let plan = SDKFeatureDefaults.plan(onByDefault: defaults, environment: [:])
        #expect(plan.set[key] == "2")
        #expect(SDKFeatureDefaults.plan(onByDefault: defaults, environment: [key: ""]).set[key] == "2")
        #expect(SDKFeatureDefaults.plan(onByDefault: defaults, environment: plan.set).set[key] == "2")
        #expect(LaunchAgent.passthroughEnvironment(from: plan.set, injected: [])[key] == nil)
        let other = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Pro")
        #expect(SDKFeatureDefaults.plan(onByDefault: other, environment: plan.set).unset.contains(key))
        #expect(SDKFeatureDefaults.summary(environment: plan.set, injected: Set(plan.injected))?
            .contains("\(key)=2") == true)
        for value in ["0", "1", "3", "4", "5", "6", " 4 ", "invalid"] {
            var overridden = plan.set
            overridden[key] = value
            let child = SDKFeatureDefaults.plan(onByDefault: defaults, environment: overridden)
            #expect(child.set[key] == nil && !child.unset.contains(key))
            #expect(LaunchAgent.passthroughEnvironment(from: overridden, injected: [])[key]
                == (["4", "5"].contains(value) ? value : nil), "\(key)=\(value)")
        }
        let explicit = SDKFeatureDefaults.plan(onByDefault: defaults, environment: [key: "2"])
        #expect(!explicit.injected.contains(key) && explicit.set[key] == nil && !explicit.unset.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "2"], injected: [])[key] == nil)
    }

    @Test func maxChildKeepsQwen4ButClearsInheritedUltraOnlyDefaults() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let parent = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [:])
        let maxDefaults = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max")
        let child = SDKFeatureDefaults.plan(onByDefault: maxDefaults, environment: parent.set)
        #expect(child.set[SDKFeatureDefaults.qwen4CohortRowsKey] == "2")
        #expect(Set(child.unset) == Set(SDKFeatureDefaults.gemmaFusedDecode))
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
