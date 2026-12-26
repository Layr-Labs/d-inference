import Foundation
@testable import ProviderCore
import Testing

/// Inkling 2's layer step with 32 outputs in a threadgroup is a repair for chips older
/// than an M5: every other chip starts with it, an M5 never does, and an operator's
/// value wins.
@Suite struct InklingLayerOutputsDefaultsTests {
    static let key = SDKFeatureDefaults.inklingLayerOutputsKey
    static let m5 = ["Apple M5", "Apple M5 Pro", "Apple M5 Max", "Apple M5 Ultra"]
    static let others = ["M1", "M2", "M3", "M4"].flatMap { chip in
        ["", " Pro", " Max", " Ultra"].map { "Apple \(chip)\($0)" }
    } + ["Apple M6", "Apple M1 (Virtual)", "Unknown", ""]

    /// What the library reads after a start, with a GPU that has no 64-bit atomic maximum.
    static func read(_ values: [String: String] = [:], chip: String, installed: Bool) -> String? {
        SDKGPULimitDefaultsTests.started(values, chip: chip, installed: installed)[key]
    }

    @Test(arguments: others, [false, true])
    func everyOtherChipStartsWithItAndAnOperatorsValueWins(chip: String, installed: Bool) {
        #expect(Self.read(chip: chip, installed: installed) == "32")
        for own in ["0", "8", "16"] {
            #expect(Self.read([Self.key: own], chip: chip, installed: installed) == own)
        }
    }

    @Test(arguments: m5, [false, true])
    func anM5StartsWithoutIt(chip: String, installed: Bool) {
        #expect(Self.read(chip: chip, installed: installed) == nil)
        #expect(!SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip).contains(Self.key))
        #expect(Self.read([Self.key: "32"], chip: chip, installed: installed) == "32")
    }

    /// A repair, not a speed setting: the emergency off leaves it on.
    @Test(arguments: others, [false, true])
    func theEmergencyOffKeepsTheRepair(chip: String, installed: Bool) {
        #expect(!SDKFeatureDefaults.fasterIn0113.contains(Self.key))
        #expect(Self.read([SDKFeatureDefaults.faster0113Key: "0"], chip: chip, installed: installed) == "32")
    }

    /// A child process decides again, and the start line names it with its value.
    @Test func aChildDecidesAgainAndTheStartLineNamesIt() throws {
        let parent = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M3 Ultra"), environment: [:])
        #expect(parent.set[Self.key] == "32")
        #expect(LaunchAgent.passthroughEnvironment(from: parent.set, injected: [])[Self.key] == nil)
        for chip in Self.m5 {
            let child = SDKFeatureDefaults.plan(
                onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip), environment: parent.set)
            #expect(child.unset.contains(Self.key) && child.set[Self.key] == nil, "\(chip)")
        }
        let line = try #require(SDKFeatureDefaults.summary(environment: [Self.key: "32"], injected: [Self.key]))
        #expect(line.contains("\(Self.key)=32"))
    }

    /// An M3 Ultra's list of GPU programs holds the ones without the repair, so with it
    /// the practice texts run, as before the list. An M5 Ultra keeps its list.
    @Test func anM3UltraUsesItsListOnlyWithoutTheRepair() {
        func list(_ gpu: String, _ value: String?) -> Data? {
            KernelWarmup.list(
                modelType: "inkling2_loop", architecture: gpu, environment: value.map { [Self.key: $0] } ?? [:])
        }
        #expect(list("applegpu_g15d", SDKFeatureDefaults.defaultValue(for: Self.key)) == nil)
        #expect(list("applegpu_g15d", "0") != nil)
        for value in [nil, "0", "32"] { #expect(list("applegpu_g17d", value) != nil) }
        #expect(KernelWarmup.list(
            modelType: "gemma4", architecture: "applegpu_g15d", environment: [Self.key: "32"]) != nil)
    }
}
