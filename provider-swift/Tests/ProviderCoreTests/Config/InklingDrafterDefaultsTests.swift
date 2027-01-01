import Foundation
@testable import MLXLMCommon
@testable import ProviderCore
import Testing

/// Inkling 2 Mini's small drafter is on by default on every chip, its fixed draft count
/// on three of them only (an M1: `SDKGPULimitDefaultsTests`). No other model gets any
/// of it, and an operator's off arrives, from a terminal and in the installed service.
@Suite struct InklingDrafterDefaultsTests {
    static let settings = SDKFeatureDefaults.inklingDrafterSettings
    static let ultras = ["Apple M5 Ultra", "Apple M3 Ultra"]
    static let otherChips = [
        "Apple M5", "Apple M5 Pro", "Apple M5 Max", "Apple M4 Max", "Apple M3", "Apple M3 Max", "Apple M2 Ultra",
        "Unknown",
    ]
    static let chips = ultras + otherChips
    static let fixedCountChips = ultras + ["Apple M5 Max"]
    static let inkling = "thinkingmachines/Inkling-2-Mini"
    static let sdkStride = GemmaLayerSubmission.sdkEnvironmentKey

    /// What the engine reads after a start with the operator's values.
    static func started(_ operatorValues: [String: String] = [:], chip: String, installed: Bool) -> [String: String] {
        var held = installed
            ? LaunchAgent.passthroughEnvironment(from: operatorValues, injected: [], qwen4ResidencyProjected: false)
            : operatorValues
        let variables = ServingProcessEnvironment.Variables(
            read: { held }, unset: { held[$0] = nil }, set: { held[$0] = $1 })
        _ = ServingProcessEnvironment.scrubAtLaunch(variables, injected: [], qwen4ResidencyProjected: false)
        let plan = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip), environment: held)
        held.merge(plan.set) { _, set in set }
        for key in plan.unset { held[key] = nil }
        return held
    }

    /// The version that was compared word for word with 0.11.0, without the two
    /// process-wide keys it was measured with.
    @Test func theSettingsAreTheOnesThatWereCompared() {
        #expect(SDKFeatureDefaults.inklingDrafterValues == [
            "DARKBLOOM_INKLING_MTP_FIXED_DRAFT": "7", "DARKBLOOM_INKLING2_ADAPTIVE_DEPTH": "1",
            "DARKBLOOM_INKLING2_DSPARK_BITS": "6", "DARKBLOOM_INKLING2_DSPARK_ATTN_BITS": "8",
            "DARKBLOOM_INKLING2_DSPARK_APPROX_BASE": "1", "DARKBLOOM_INKLING2_DSPARK_BASE_BITS": "6",
            "DARKBLOOM_INKLING2_DSPARK_FOLD_BITS": "4", "DARKBLOOM_INKLING2_DSPARK_CTX_Q8": "1",
            "DARKBLOOM_INKLING2_DSPARK_SHORTLIST": "1", "DARKBLOOM_INKLING2_DSPARK_FUSED_KERNELS": "1",
            "DARKBLOOM_INKLING2_DSPARK_LAST_TRIM": "1", "DARKBLOOM_INKLING2_DSPARK_EARLY_CTX": "1",
            "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS": "1", "DARKBLOOM_INKLING2_MTP_CB_OPS": "80",
            "DARKBLOOM_INKLING2_ROW_SKIP": "1", "DARKBLOOM_INKLING2_SIBLING_VERIFY": "0",
            "DARKBLOOM_INKLING_LAYER_SUBMIT": "1",
        ])
    }

    /// The fixed count's prices are the Ultras': a chip nobody measured measures itself.
    static func gets(_ key: String, _ chip: String) -> Bool {
        fixedCountChips.contains(chip) || !SDKFeatureDefaults.inklingFixedCount.contains(key)
    }

    @Test(arguments: chips, [false, true])
    func everyChipGetsItAndThreeTheFixedCount(chip: String, installed: Bool) {
        let read = Self.started(chip: chip, installed: installed)
        for setting in Self.settings {
            #expect(read[setting.key] == (Self.gets(setting.key, chip) ? setting.value : nil), "\(setting.key)")
        }
        #expect(read["DARKBLOOM_INKLING2_SIBLING_VERIFY"] == "0", "with the small drafter it could change a word")
    }

    /// The two Ultras keep the settings their kernel lists were recorded with.
    @Test(arguments: [false, true])
    func theTwoSettingsBesideTheDrafterAreOnWhereNoListForbidsThem(installed: Bool) {
        let length = SDKFeatureDefaults.inklingAnyPromptLengthKey, ban = SDKFeatureDefaults.inklingBannedTokenHeadKey
        for chip in Self.otherChips {
            let read = Self.started(chip: chip, installed: installed)
            #expect(read[length] == "1" && read[ban] == (Self.fixedCountChips.contains(chip) ? "1" : nil), "\(chip)")
            let off = Self.started([SDKFeatureDefaults.faster0113Key: "0"], chip: chip, installed: installed)
            #expect(off[length] == nil && off[ban] == nil, "\(chip)")
        }
        let m5 = Self.started(chip: Self.ultras[0], installed: installed)
        let m3 = Self.started(chip: Self.ultras[1], installed: installed)
        #expect(m5[length] == "1" && m5[ban] == nil)
        #expect(m3[length] == nil && m3[ban] == "1")
    }

    /// Every name says Inkling, none is a process-wide switch of the engine, and
    /// nothing any other model gets by default is among them.
    @Test(arguments: chips)
    func noOtherModelsSwitchIsSet(chip: String) {
        #expect(Self.settings.allSatisfy { $0.key.hasPrefix("DARKBLOOM_INKLING") })
        let read = Self.started(chip: chip, installed: false)
        for key in [Self.sdkStride, "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL", "DARKBLOOM_CBV2_MTP_COLD_REFRESH"] {
            #expect(read[key] == nil, "\(key)")
        }
        let others = SDKFeatureDefaults.onByDefault + SDKFeatureDefaults.m5UltraOnly + SDKFeatureDefaults.m3UltraOnly
            + SDKFeatureDefaults.shippingProfiles.values.flatMap(\.keys)
        #expect(Set(others).isDisjoint(with: SDKFeatureDefaults.inklingDrafterKeys))
    }

    /// One process, several engines: only Inkling 2's gets the stride.
    @Test(arguments: chips)
    func onlyInklingsEngineSubmitsEarly(chip: String) {
        let read = Self.started(chip: chip, installed: false)
        func stride(_ model: String, _ environment: [String: String]) -> Int? {
            var config = CBv2EngineLoopConfig()
            let decision = InklingLayerSubmission.decide(modelID: model, chipName: chip, environment: environment)
            GemmaLayerSubmission.apply(decision.stride, to: &config)
            #expect(config.layerSubmissionIncludesPrefill == nil)
            return config.layerSubmissionStride
        }
        #expect(stride(Self.inkling, read) == CBv2LayerSubmission.stride("1"))
        for other in ["qwen4-35b-a3b", "qwen3.6-35b-a3b-vl-mtp-mxfp8", "gpt-oss-20b"] {
            #expect(stride(other, read) == nil, "\(other)")
        }
        // Gemma's own rule decides for Gemma, as before.
        let gemma = MTPAcceptancePolicy.gemmaQATModelID
        for environment in [read, [InklingLayerSubmission.environmentKey: "1"], [GemmaLayerSubmission.environmentKey: "0"]] {
            #expect(InklingLayerSubmission.decide(modelID: gemma, chipName: chip, environment: environment)
                == GemmaLayerSubmission.decide(modelID: gemma, chipName: chip, environment: environment))
        }
        for off in ["0", "off", "false", "no", ""] {
            #expect(stride(Self.inkling, [InklingLayerSubmission.environmentKey: off]) == nil, "\(off)")
        }
        #expect(stride(Self.inkling, read.merging([Self.sdkStride: "0"]) { $1 }) == nil, "the operator's wins")
    }

    @Test(arguments: chips, [false, true])
    func anOperatorsOffArrivesForEachOfThem(chip: String, installed: Bool) {
        for setting in Self.settings {
            for value in Set([setting.rollback, "0"]) {
                let read = Self.started([setting.key: value], chip: chip, installed: installed)
                #expect(read[setting.key] == value, "\(setting.key)=\(value)")
                for other in Self.settings where other.key != setting.key {
                    let value = Self.gets(other.key, chip) ? other.value : nil
                    #expect(read[other.key] == value, "\(other.key) beside \(setting.key)")
                }
            }
        }
    }

    /// The one emergency off takes all of the speed back. Rows are left out as
    /// in 0.11.2, and the second candidate stays off: that repairs answers.
    @Test(arguments: chips, [false, true])
    func theEmergencyOffTakesTheDrafterBack(chip: String, installed: Bool) {
        let read = Self.started([SDKFeatureDefaults.faster0113Key: "0"], chip: chip, installed: installed)
        #expect(read[SDKFeatureDefaults.faster0113Key] == "0")
        let kept = ["DARKBLOOM_INKLING2_ROW_SKIP": "1", "DARKBLOOM_INKLING2_SIBLING_VERIFY": "0"]
        for setting in Self.settings { #expect(read[setting.key] == kept[setting.key], "\(setting.key)") }
        #expect(InklingLayerSubmission.decide(modelID: Self.inkling, chipName: chip, environment: read).stride == nil)
        #expect(Inkling2MTPProfilePolicy.fixedDraftTokens(
            cap: Inkling2MTPProfilePolicy.maxDraftTokens(environment: read), environment: read).tokens == nil)
    }

    /// The library leaves the second candidate out on every chip; no start turns
    /// it on, `DARKBLOOM_FASTER_0113=0` included, and an operator's `1` arrives.
    @Test(arguments: chips)
    func noStartBringsTheSecondCandidateBack(chip: String) {
        let key = "DARKBLOOM_INKLING2_SIBLING_VERIFY"
        for installed in [false, true] {
            for given in [[:], [SDKFeatureDefaults.faster0113Key: "0"]] {
                #expect([nil, "0"].contains(Self.started(given, chip: chip, installed: installed)[key]))
            }
            #expect(Self.started([key: "1"], chip: chip, installed: installed)[key] == "1")
        }
    }

    /// A build without the default drops what its parent set.
    @Test func aChildDropsWhatAParentSet() {
        let parent = Self.started(chip: Self.chips[0], installed: false)
        #expect(LaunchAgent.passthroughEnvironment(from: parent, injected: [])
            .keys.allSatisfy { !SDKFeatureDefaults.inklingDrafterKeys.contains($0) })
        let child = SDKFeatureDefaults.plan(onByDefault: [], environment: parent)
        #expect(Set(child.unset).isSuperset(of: SDKFeatureDefaults.inklingDrafterKeys))
    }
}
