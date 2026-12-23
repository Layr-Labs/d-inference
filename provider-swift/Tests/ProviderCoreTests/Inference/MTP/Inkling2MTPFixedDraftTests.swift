import MLXLLM
import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DARKBLOOM_INKLING_MTP_FIXED_DRAFT` drafts the same number every round for
/// Inkling 2 (`Inkling2MTPProfilePolicy.fixedDraftTokens`). Unset: the adaptive
/// profile, unchanged.
@Suite("Inkling 2 MTP fixed draft count")
struct Inkling2MTPFixedDraftTests {
    private let key = Inkling2MTPProfilePolicy.fixedDraftKey
    private let cap = Inkling2MTPProfilePolicy.maxDraftTokens(environment: [:])

    private func fixed(_ raw: String?, cap: Inkling2MTPProfilePolicy.MaxDraft? = nil)
        -> Inkling2MTPProfilePolicy.FixedDraft
    {
        Inkling2MTPProfilePolicy.fixedDraftTokens(
            cap: cap ?? self.cap, environment: raw.map { [key: $0] } ?? [:])
    }

    @Test func unsetBlankAndZeroStayAdaptive() {
        #expect(key == "DARKBLOOM_INKLING_MTP_FIXED_DRAFT")
        for raw in [nil, "", "  ", "0"] {
            #expect(fixed(raw) == .init(tokens: nil, unrecognized: nil))
        }
        let config = Inkling2MTPProfilePolicy.engineConfig(maxDraft: cap, fixedDraft: fixed(nil).tokens)
        let shipped = Inkling2DSparkDrafter.defaultMTPConfig()
        #expect(config.fixedDraftTokens == nil && config.maxDraftTokens == shipped.maxDraftTokens)
        #expect(config.maxAutomaticRectangularTokens == shipped.maxAutomaticRectangularTokens)
    }

    @Test(arguments: [("1", 1), (" 3 ", 3), ("7", 7), ("12", 7)])
    func aWholeNumberFixesTheDepth(raw: String, tokens: Int) {
        #expect(fixed(raw) == .init(tokens: tokens, unrecognized: nil))
        let config = Inkling2MTPProfilePolicy.engineConfig(maxDraft: cap, fixedDraft: fixed(raw).tokens)
        #expect(config.fixedDraftTokens == tokens && config.maxDraftTokens == tokens)
        #expect(config.enabled && config.maxSpeculativeBatch == 8)
    }

    @Test func theCapStillHolds() {
        let two = Inkling2MTPProfilePolicy.maxDraftTokens(
            environment: [Inkling2MTPProfilePolicy.maxDraftKey: "2"])
        #expect(fixed("5", cap: two).tokens == 2)
    }

    @Test(arguments: ["three", "3.5", "-1"])
    func anythingElseStaysAdaptiveAndIsReported(raw: String) {
        #expect(fixed(raw) == .init(tokens: nil, unrecognized: raw))
    }

    @Test func theSwitchReachesABackgroundProvider() {
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "3"])[key] == "3")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
