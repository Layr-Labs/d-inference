// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// `DARKBLOOM_GEMMA_MTP_JSON_DRAFTS` (`SDKFeatureDefaults.gemmaJSONDraftsKey`):
/// off by default, the served Gemma 4 only, and only for constraints with a
/// pure preview. An operator's `DARKBLOOM_CBV2_MTP_GRAMMAR` wins.
@Suite("Gemma JSON drafts switch")
struct GemmaJSONDraftsSwitchTests {
    private func apply(_ on: SDKFeatureDefaults.GemmaJSONDrafts, modelId: String = MTPAcceptancePolicy.gemmaQATModelID,
                       shared: String? = nil) -> (on: [String], config: CBv2MTPConfig) {
        var config = CBv2MTPConfig(enabled: true, constrainedSpeculation: shared == "1", freeSpanSpeculation: false)
        let named = SDKFeatureDefaults.applyMTPDefaults(
            to: &config, modelId: modelId, environment: shared.map { [SDKFeatureDefaults.grammarMTPKey: $0] } ?? [:],
            processEnvironment: [:], gemmaJSONDrafts: on)
        return (named, config)
    }

    @Test func onlyTheServedGemmaAndOnlyWithAPreview() {
        #expect(SDKFeatureDefaults.gemmaJSONDrafts == .off)
        for exact in [nil, "0", "1"] {
            for value in [nil, "", "0", "on", "3"] {
                #expect(SDKFeatureDefaults.gemmaJSONDraftsSetting(value, exact: exact) == .off)
            }
            #expect(SDKFeatureDefaults.gemmaJSONDraftsSetting(" 1 ", exact: exact) == .inCompany)
        }
        #expect(SDKFeatureDefaults.gemmaJSONDraftsSetting("2", exact: "1") == .always)
        let off = apply(.off)
        #expect(!off.config.constrainedSpeculation && !off.config.constrainedSpeculationNeedsPreview)
        #expect(!off.on.contains(SDKFeatureDefaults.gemmaJSONDraftsKey))
        for setting in [SDKFeatureDefaults.GemmaJSONDrafts.inCompany, .always] {
            let on = apply(setting)
            #expect(on.config.constrainedSpeculation && on.config.constrainedSpeculationNeedsPreview)
            #expect(on.config.constrainedRowsDraftOnlyInCompany == (setting == .inCompany))
            #expect(on.on.contains(SDKFeatureDefaults.gemmaJSONDraftsKey))
        }
        #expect(!apply(.always, modelId: "some/other-build").config.constrainedSpeculation)
    }

    /// A lone JSON answer never drafts inexactly: `2` without the exact rounds
    /// leaves the configuration as it is with the switch off, and the load line says so.
    @Test func aLoneAnswerDraftsOnlyWithExactRounds() {
        #expect(SDKFeatureDefaults.gemmaExactJSONKey == "DARKBLOOM_GEMMA4_MTP_EXACT_JSON")
        for exact in [nil, "", "0", "true", " 1"] {
            #expect(SDKFeatureDefaults.gemmaJSONDraftsSetting("2", exact: exact) == .refused)
        }
        let (off, refused) = (apply(.off), apply(.refused))
        #expect(!refused.config.constrainedSpeculation && !refused.config.constrainedSpeculationNeedsPreview)
        #expect(refused.config.constrainedRowsDraftOnlyInCompany == off.config.constrainedRowsDraftOnlyInCompany)
        #expect(refused.on.contains(SDKFeatureDefaults.gemmaJSONDraftsRefusal))
        #expect(refused.on.filter { $0 != SDKFeatureDefaults.gemmaJSONDraftsRefusal } == off.on)
        #expect(apply(.refused, modelId: "some/other-build").on == apply(.off, modelId: "some/other-build").on)
        let line = SDKFeatureDefaults.gemmaJSONDraftsRefusal
        #expect(line.contains("DARKBLOOM_GEMMA_MTP_JSON_DRAFTS=2 IGNORED") && line.contains("DARKBLOOM_GEMMA4_MTP_EXACT_JSON=1"))
    }

    @Test func theOperatorsSharedSwitchWins() {
        #expect(!apply(.always, shared: "0").config.constrainedSpeculation)
        let shared = apply(.inCompany, shared: "1")
        #expect(shared.config.constrainedSpeculation && !shared.config.constrainedSpeculationNeedsPreview)
        #expect(!shared.config.constrainedRowsDraftOnlyInCompany)
    }
}
