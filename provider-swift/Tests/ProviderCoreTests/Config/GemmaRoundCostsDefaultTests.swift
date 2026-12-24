import Testing
@testable import MLXLLM
@testable import ProviderCore

/// A bare `1` is a valid number for Gemma 4's constant round costs (one draft as cheap as a plain step, never two), so
/// a default that only said "on" would move her drafts without a word in the log.
@Suite struct GemmaRoundCostsDefaultTests {
    typealias Start = ReleaseSettingWayBackTests

    @Test func theSDKReadsBothCostsFromWhatAnM5UltraStartsWith() {
        let key = SDKFeatureDefaults.gemmaRoundCosts
        #expect(key == Gemma4CBv2MTPDrafter.roundCostsKey)
        func costs(_ operatorValues: [String: String], _ installed: Bool, _ arguments: [String]) -> [Double]? {
            Gemma4CBv2MTPDrafter.roundCosts(
                Start.started(operatorValues, installed: installed, arguments: arguments).process[key])
        }
        for installed in [false, true] {
            for arguments in [Start.alone, Start.beside] {
                #expect(costs([:], installed, arguments) == [1.6, 1.94])
                #expect(costs([key: "0"], installed, arguments) == nil)
                #expect(costs(Start.back, installed, arguments) == nil)
            }
        }
    }
}
