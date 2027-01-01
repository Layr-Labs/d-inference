import Foundation
@testable import ProviderCore
import Testing

/// Two settings keep Inkling 2 from handing matrices over in threadgroup memory: 32
/// outputs in her layer step and the small drafter's attention loading from the cache.
/// Every chip but an M5 starts with both, an M5 with neither, and an operator's value wins.
@Suite struct InklingLayerOutputsDefaultsTests {
    static let key = SDKFeatureDefaults.inklingLayerOutputsKey
    static let shipped = [key: "32", "DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT": "1"]
    static let m5 = ["Apple M5", "Apple M5 Pro", "Apple M5 Max", "Apple M5 Ultra"]
    static let others = ["M1", "M2", "M3", "M4"].flatMap { chip in
        ["", " Pro", " Max", " Ultra"].map { "Apple \(chip)\($0)" }
    } + ["Apple M6", "Apple M1 (Virtual)", "Unknown", ""]

    /// What the library reads of the two after a start, with a GPU that has no 64-bit atomic maximum.
    static func read(_ values: [String: String] = [:], chip: String, installed: Bool) -> [String: String] {
        SDKGPULimitDefaultsTests.started(values, chip: chip, installed: installed)
            .filter { shipped.keys.contains($0.key) }
    }

    @Test(arguments: others, [false, true])
    func everyOtherChipStartsWithItAndAnOperatorsValueWins(chip: String, installed: Bool) {
        #expect(Set(SDKFeatureDefaults.inklingBeforeM5) == Set(Self.shipped.keys))
        #expect(Self.read(chip: chip, installed: installed) == Self.shipped)
        for (key, own) in [(Self.key, "0"), (Self.key, "8"), (Self.key, "16"),
                           (SDKFeatureDefaults.inklingDrafterDirectKey, "0")] {
            #expect(Self.read([key: own], chip: chip, installed: installed)
                == Self.shipped.merging([key: own]) { $1 }, "\(key)=\(own)")
        }
    }

    @Test(arguments: m5, [false, true])
    func anM5StartsWithoutIt(chip: String, installed: Bool) {
        #expect(Self.read(chip: chip, installed: installed).isEmpty)
        #expect(Self.read(Self.shipped, chip: chip, installed: installed) == Self.shipped)
    }

    /// Repairs, not speed settings: the emergency off leaves them on.
    @Test(arguments: others, [false, true])
    func theEmergencyOffKeepsTheRepair(chip: String, installed: Bool) {
        #expect(SDKFeatureDefaults.fasterIn0113.isDisjoint(with: Self.shipped.keys))
        #expect(Self.read([SDKFeatureDefaults.faster0113Key: "0"], chip: chip, installed: installed) == Self.shipped)
    }

    /// A child process decides again, and the start line names each with its value.
    @Test func aChildDecidesAgainAndTheStartLineNamesIt() throws {
        let parent = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: "Apple M3 Ultra"), environment: [:])
        let forwarded = LaunchAgent.passthroughEnvironment(from: parent.set, injected: [])
        let line = try #require(SDKFeatureDefaults.summary(environment: Self.shipped, injected: Set(Self.shipped.keys)))
        for (key, value) in Self.shipped {
            #expect(parent.set[key] == value && forwarded[key] == nil, "\(key)")
            #expect(line.contains("\(key)=\(value)"))
            for chip in Self.m5 {
                let child = SDKFeatureDefaults.plan(
                    onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip), environment: parent.set)
                #expect(child.unset.contains(key) && child.set[key] == nil, "\(chip) \(key)")
            }
        }
    }

    /// An M3 Ultra's list of GPU programs holds the ones without the layer step's repair, so with
    /// it the practice texts run, as before the list. An M5 Ultra keeps its list.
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
