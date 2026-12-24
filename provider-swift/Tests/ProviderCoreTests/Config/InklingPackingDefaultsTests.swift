import Foundation
@testable import ProviderCore
import Testing

/// Inkling 2 Mini's packed attention weights are on by default on an M3 Ultra, the only chip their
/// speed was measured on, and only all seven settings together.
@Suite struct InklingPackingDefaultsTests {
    static let settings = SDKFeatureDefaults.inklingPackingSettings
    static let ultra = "Apple M3 Ultra"

    /// Exactly what was measured. A zero that went missing would keep gigabytes more in memory.
    @Test func theSettingsAreTheOnesThatWereMeasured() {
        #expect(SDKFeatureDefaults.inklingPackingValues == [
            "DARKBLOOM_INKLING2_LOSSLESS_CODEC": "1", "DARKBLOOM_INKLING2_PACKED_TILES_ONLY": "1",
            "DARKBLOOM_INKLING2_PREFILL_UNEMBED": "0", "DARKBLOOM_INKLING2_EXPERT_WTILE_UP": "0",
            "DARKBLOOM_INKLING2_EXPERT_WTILE_DOWN": "0", "DARKBLOOM_INKLING2_DEC_BITREV": "0",
            "DARKBLOOM_INKLING2_MX_PLANE": "0",
        ])
        #expect(Set(SDKFeatureDefaults.inklingPackingKeys).isDisjoint(with: SDKFeatureDefaults.inklingDrafterKeys))
    }

    @Test(arguments: [false, true])
    func anM3UltraGetsAllSeven(installed: Bool) {
        let read = InklingDrafterDefaultsTests.started(chip: Self.ultra, installed: installed)
        for setting in Self.settings { #expect(read[setting.key] == setting.value, "\(setting.key)") }
    }

    @Test(arguments: [
        "Apple M5 Ultra", "Apple M5 Max", "Apple M5 Pro", "Apple M5", "Apple M4 Max", "Apple M3 Max", "Apple M3",
        "Apple M2 Ultra", "Apple M1 Ultra", "Unknown",
    ])
    func noOtherChipGetsAnyOfThem(chip: String) {
        let read = InklingDrafterDefaultsTests.started(chip: chip, installed: false)
        for setting in Self.settings { #expect(read[setting.key] == nil, "\(setting.key)") }
    }

    @Test(arguments: [false, true])
    func anOperatorsValueArrivesForEachOfThem(installed: Bool) {
        for setting in Self.settings {
            let read = InklingDrafterDefaultsTests.started(
                [setting.key: setting.rollback], chip: Self.ultra, installed: installed)
            #expect(read[setting.key] == setting.rollback, "\(setting.key)")
            for other in Self.settings where other.key != setting.key {
                #expect(read[other.key] == other.value, "\(other.key) beside \(setting.key)")
            }
        }
    }

    @Test(arguments: [false, true])
    func theEmergencyOffTakesAllSevenBack(installed: Bool) {
        let read = InklingDrafterDefaultsTests.started(
            [SDKFeatureDefaults.faster0113Key: "0"], chip: Self.ultra, installed: installed)
        for setting in Self.settings { #expect(read[setting.key] == nil, "\(setting.key)") }
    }

    /// The start line names each with its value: a bare name would read as on.
    @Test func theStartLineShowsTheValues() throws {
        let line = try #require(SDKFeatureDefaults.summary(
            environment: SDKFeatureDefaults.inklingPackingValues, injected: Set(SDKFeatureDefaults.inklingPackingKeys)))
        for setting in Self.settings { #expect(line.contains("\(setting.key)=\(setting.value)"), "\(setting.key)") }
    }

    @Test func aChildOnAnotherChipDropsThem() {
        let parent = InklingDrafterDefaultsTests.started(chip: Self.ultra, installed: false)
        let child = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M5 Ultra"), environment: parent)
        #expect(Set(child.unset).isSuperset(of: SDKFeatureDefaults.inklingPackingKeys))
    }
}
