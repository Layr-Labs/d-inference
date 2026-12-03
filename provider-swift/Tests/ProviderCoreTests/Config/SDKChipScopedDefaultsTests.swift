import Testing
@testable import ProviderCore

/// Process-wide SDK switches on by default only on an M5 Ultra
/// (`SDKFeatureDefaults.m5UltraOnly`: Inkling 2 DSpark row blocks in this
/// release), with an operator's value still winning.
@Suite("SDK chip-scoped defaults")
struct SDKChipScopedDefaultsTests {
    static let key = "DARKBLOOM_TEST_CHIP_SCOPED_SWITCH"

    @Test func thisReleaseScopesInklingRowBlocksToAnM5Ultra() {
        let rowBlocks = "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS"
        #expect(SDKFeatureDefaults.m5UltraOnly == [rowBlocks])
        #expect(!SDKFeatureDefaults.onByDefault.contains(rowBlocks))
        #expect(SDKFeatureDefaults.injectableKeys.contains(rowBlocks))
        #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra") == SDKFeatureDefaults.onByDefault + [rowBlocks])
        for chip in ["Apple M5 Max", "Apple M5 Pro", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            #expect(SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip) == SDKFeatureDefaults.onByDefault, "\(chip)")
        }
    }

    @Test func aScopedSwitchIsOnOnlyOnAnM5Ultra() {
        let ultra = SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra", m5Ultra: [Self.key])
        #expect(ultra == SDKFeatureDefaults.onByDefault + [Self.key])
        for chip in ["Apple M5 Max", "Apple M5 Pro", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            let list = SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip, m5Ultra: [Self.key])
            #expect(!list.contains(Self.key), "\(chip)")
        }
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
