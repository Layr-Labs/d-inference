import Foundation
@testable import ProviderCore
import Testing

/// Inkling 2's small output head needs a 64-bit atomic maximum, which an M1's GPU does
/// not have. Such a Mac starts with the full output layer, and with the draft count
/// that measured time picks. No other chip's start changes.
@Suite struct SDKGPULimitDefaultsTests {
    static let head = SDKFeatureDefaults.inklingOutputHeadKey
    static let fixedCount = [Inkling2MTPProfilePolicy.fixedDraftKey, "DARKBLOOM_INKLING2_ADAPTIVE_DEPTH"]
    static let m1 = ["Apple M1", "Apple M1 Pro", "Apple M1 Max", "Apple M1 Ultra"]
    static let later = [
        "Apple M2", "Apple M2 Pro", "Apple M2 Max", "Apple M2 Ultra", "Apple M3", "Apple M3 Pro", "Apple M3 Max",
        "Apple M3 Ultra", "Apple M4", "Apple M4 Pro", "Apple M4 Max", "Apple M5", "Apple M5 Pro", "Apple M5 Max",
        "Apple M5 Ultra",
    ]

    /// What a start makes of the operator's values.
    static func started(
        _ values: [String: String] = [:], chip: String, installed: Bool, gpu: () -> Bool? = { false }
    ) -> [String: String] {
        let held = installed ? LaunchAgent.passthroughEnvironment(from: values, injected: []) : values
        let keys = SDKFeatureDefaults.startOnByDefault(chipName: chip, gpuHasAtomicMaximum64: gpu)
        return held.merging(SDKFeatureDefaults.plan(onByDefault: keys, environment: held).set) { _, set in set }
    }

    @Test(arguments: m1, [false, true])
    func anM1TakesTheFullOutputLayerAndMeasuresItsDraftCount(chip: String, installed: Bool) {
        let read = Self.started(chip: chip, installed: installed)
        #expect(read[Self.head] == "0")
        for key in Self.fixedCount { #expect(read[key] == nil, "\(key)") }
        for setting in SDKFeatureDefaults.inklingDrafterSettings where !Self.fixedCount.contains(setting.key) {
            #expect(read[setting.key] == setting.value, "\(setting.key)")
        }
        #expect(Self.started([Self.head: "1"], chip: chip, installed: installed)[Self.head] == "1")
    }

    /// Its GPU is not asked: a wrong answer could not reach it.
    @Test(arguments: later)
    func anM2AndLaterStartsAsItsChipDoes(chip: String) {
        let keys = SDKFeatureDefaults.startOnByDefault(chipName: chip, gpuHasAtomicMaximum64: { false })
        #expect(keys == SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip))
        #expect(!keys.contains(Self.head))
    }

    /// The GPU's word counts, not the name's; without one the full layer runs, as it does everywhere.
    @Test(arguments: m1 + ["Apple M1 (Virtual)", "Unknown"])
    func theGPUDecides(chip: String) {
        #expect(Self.started(chip: chip, installed: false, gpu: { true })[Self.head] == nil)
        #expect(Self.started(chip: chip, installed: false, gpu: { false })[Self.head] == "0")
        #expect(Self.started(chip: chip, installed: false, gpu: { nil })[Self.head] == "0")
    }

    /// A repair, not a speed setting: the emergency off leaves it on.
    @Test(arguments: [false, true])
    func theEmergencyOffKeepsTheRepair(installed: Bool) {
        #expect(!SDKFeatureDefaults.fasterIn0113.contains(Self.head))
        let read = Self.started([SDKFeatureDefaults.faster0113Key: "0"], chip: Self.m1[2], installed: installed)
        #expect(read[Self.head] == "0")
    }

    /// A child process decides again, and the start line names it with its value.
    @Test func aChildDecidesAgainAndTheStartLineNamesIt() throws {
        let child = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M2 Max"),
            environment: Self.started(chip: Self.m1[2], installed: false))
        #expect(child.unset.contains(Self.head))
        let line = try #require(SDKFeatureDefaults.summary(environment: [Self.head: "0"], injected: [Self.head]))
        #expect(line.contains("\(Self.head)=0"))
    }
}
