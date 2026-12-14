import Testing
@testable import ProviderCore

/// Process-wide SDK switches on by default only on an M5 Ultra
/// (`SDKFeatureDefaults.m5UltraOnly`), with an operator's value still winning.
@Suite("SDK chip-scoped defaults")
struct SDKChipScopedDefaultsTests {
    static let key = "DARKBLOOM_TEST_CHIP_SCOPED_SWITCH"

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

    @Test func thisReleaseScopesItsSwitchesToAnM5Ultra() {
        let scoped = ["DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA_LAYER_SUBMIT"]
        #expect(SDKFeatureDefaults.m5UltraOnly == scoped + [SDKFeatureDefaults.qwen4CohortRowsKey])
        for key in scoped {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            // A default is only a kill switch if the installed service forwards `0`.
            #expect(LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
        }
        #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
            == SDKFeatureDefaults.onByDefault + scoped + [SDKFeatureDefaults.qwen4CohortRowsKey])
        for chip in ["Apple M5 Max", "Apple M5 Pro", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip) == SDKFeatureDefaults.onByDefault, "\(chip)")
        }
    }

    @Test func qwen4DraftsOnlySoloOnUltraWithoutPersistingTheThreshold() {
        let key = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra")
        let plan = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [:])
        #expect(plan.set[key] == "2")
        #expect(SDKFeatureDefaults.plan(onByDefault: ultra, environment: plan.set).set[key] == "2")
        #expect(LaunchAgent.passthroughEnvironment(from: plan.set, injected: [])[key] == nil)
        let other = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Max")
        #expect(SDKFeatureDefaults.plan(onByDefault: other, environment: plan.set).unset.contains(key))
        #expect(SDKFeatureDefaults.summary(environment: plan.set, injected: Set(plan.injected))?
            .contains("\(key)=2") == true)
        for value in ["0", "4", "5"] {
            var overridden = plan.set
            overridden[key] = value
            let child = SDKFeatureDefaults.plan(onByDefault: ultra, environment: overridden)
            #expect(child.set[key] == nil && !child.unset.contains(key))
        }
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "5"], injected: [])[key] == "5")
    }

    @Test func aScopedSwitchIsOnOnlyOnAnM5Ultra() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra", m5Ultra: [Self.key])
        #expect(ultra == SDKFeatureDefaults.onByDefault + [Self.key])
        for chip in ["Apple M5 Max", "Apple M5 Pro", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            let list = SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip, m5Ultra: [Self.key])
            #expect(!list.contains(Self.key), "\(chip)")
        }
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
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra", m5Ultra: [Self.key])
        #expect(SDKFeatureDefaults.projection(onByDefault: ultra, environment: [:])[Self.key] == "1")
        #expect(SDKFeatureDefaults.projection(onByDefault: ultra, environment: [Self.key: "0"])[Self.key] == nil)
        let plan = SDKFeatureDefaults.plan(onByDefault: ultra, environment: [Self.key: "0"])
        #expect(plan.set[Self.key] == nil)
        #expect(!plan.injected.contains(Self.key))
    }
}
