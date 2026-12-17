// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B's grammar-aware MTP default (`SDKFeatureDefaults`,
/// `qwen4GrammarMTPModelTypes`): by model type, where constraint spans are on,
/// under its own switch `DARKBLOOM_QWEN4_MTP_GRAMMAR` beside the shared
/// `DARKBLOOM_CBV2_MTP_GRAMMAR`. Off wins: it is on only while neither switch
/// is `0`, and a shared `1` never overrides the Qwen4 switch's `0`. Every other
/// model keeps the shared switch's behaviour.
@Suite("Qwen4 grammar-aware MTP default")
struct Qwen4GrammarMTPDefaultTests {
    static let a3b = "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"
    static let qwen4 = SDKFeatureDefaults.qwen4GrammarMTPKey
    static let shared = SDKFeatureDefaults.grammarMTPKey
    static let spans = SDKFeatureDefaults.constraintSpansKey
    /// A3B's stop-string MTP default (`SDKFeatureDefaults.qwen4StopStringMTPKey`)
    /// names exactly this entry while the SDK's process-wide
    /// `DARKBLOOM_MTP_STOP_STRING_ROWS` is not `0` (unset in tests), as
    /// `MTPStopStringRowsSwitchTests` reads it.
    static let stopRows: [String] = CBv2MTPConfig.envStopStringSpeculation ? [MTPStopStringRows.environmentKey] : []

    /// The engine's MTP config after the defaults step. `shared` is the SDK's
    /// reading of the shared switch (what `CBv2MTPConfig` holds before the
    /// step), and the environment carries the same value, as in a real slot.
    private func apply(modelId: String = Self.a3b, modelType: String? = "qwen4_moe",
                       shared: String? = nil, qwen4: String? = nil, spans: String? = nil, stopStrings: String? = nil,
                       processEnvironment: [String: String] = [:],
                       grammar: ToolArgumentGrammar.Setting = .models(ToolArgumentGrammar.defaultModelTypes))
        -> (on: [String], config: CBv2MTPConfig) {
        var environment: [String: String] = [:]
        environment[Self.shared] = shared
        environment[Self.qwen4] = qwen4
        environment[Self.spans] = spans
        environment[SDKFeatureDefaults.qwen4StopStringMTPKey] = stopStrings
        let sharedOn = ["1", "true", "on", "yes"].contains(shared?.lowercased() ?? "")
        let spansOn = ["1", "true", "on", "yes"].contains(spans?.lowercased() ?? "")
        var config = CBv2MTPConfig(enabled: true, constrainedSpeculation: sharedOn, freeSpanSpeculation: spansOn)
        let on = SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: modelId, environment: environment,
            processEnvironment: processEnvironment, modelType: modelType, argumentGrammar: grammar)
        return (on, config)
    }

    /// The parent's matrix (A3B id, `qwen4_moe`, unless named).
    @Test func offWinsAcrossBothSwitches() {
        let unset = apply()
        #expect(unset.config.freeSpanSpeculation && unset.config.constrainedSpeculation, "unset / unset: on")
        #expect(unset.on == [Self.spans, Self.shared] + Self.stopRows, "unset: the grammar entries and the stop-string entry")
        #expect(apply(stopStrings: "0").on == [Self.spans, Self.shared], "the Qwen4 stop-string switch off: exactly the grammar entries")
        #expect(!apply(qwen4: "0").config.constrainedSpeculation, "qwen4 0: off")
        #expect(apply(qwen4: "0").config.freeSpanSpeculation, "qwen4 0 leaves the free spans drafting")
        #expect(!apply(shared: "0").config.constrainedSpeculation, "shared 0: off")
        #expect(!apply(shared: "1", qwen4: "0").config.constrainedSpeculation, "shared 1 + qwen4 0: off")
        #expect(apply(shared: "1").config.constrainedSpeculation, "shared 1 + qwen4 unset: on")
        #expect(apply(qwen4: "1").config.constrainedSpeculation, "qwen4 1: on")
        #expect(!apply(shared: "0", qwen4: "1").config.constrainedSpeculation, "qwen4 1 + shared 0: off")
        // The Qwen4 switch's off words, either environment; anything else is not a kill.
        for word in ["0", "off", " OFF ", "false", "no"] {
            #expect(!apply(qwen4: word).config.constrainedSpeculation, "slot qwen4=\(word)")
            #expect(!apply(processEnvironment: [Self.qwen4: word]).config.constrainedSpeculation,
                    "process qwen4=\(word)")
            #expect(!apply(shared: "1", processEnvironment: [Self.qwen4: word]).config.constrainedSpeculation,
                    "shared 1 + process qwen4=\(word)")
        }
        for value in ["", "1", "on", "2", "none"] {
            #expect(apply(qwen4: value).config.constrainedSpeculation, "qwen4=\(value.debugDescription)")
        }
        // The shared switch in the process environment only (a scrubbed slot environment) still wins.
        #expect(!apply(processEnvironment: [Self.shared: "0"]).config.constrainedSpeculation)
    }

    /// It rides on constraint spans: with the argument grammar off (spans off)
    /// or the operator's spans `0`, constrained rows stay target-only.
    @Test func itRidesOnConstraintSpans() {
        let grammarOff = apply(grammar: .off)
        #expect(!grammarOff.config.freeSpanSpeculation && !grammarOff.config.constrainedSpeculation)
        #expect(grammarOff.on == Self.stopRows, "grammar off: exactly the stop-string entry")
        #expect(apply(stopStrings: "0", grammar: .off).on.isEmpty, "grammar and stop strings off: nothing")
        let spansKilled = apply(spans: "0")
        #expect(!spansKilled.config.freeSpanSpeculation && !spansKilled.config.constrainedSpeculation)
        // The operator's spans `1` with the grammar off still gives A3B grammar MTP (spans are on).
        let spansByOperator = apply(spans: "1", grammar: .off)
        #expect(spansByOperator.config.freeSpanSpeculation && spansByOperator.config.constrainedSpeculation)
    }

    /// By model type only: A3B's two types; Flash-Next and every other family
    /// keep the shared switch's behaviour, a Qwen4 `0` included.
    @Test func otherModelsKeepTheSharedSwitch() {
        #expect(apply(modelType: "qwen4_moe_text").config.constrainedSpeculation)
        #expect(apply(modelType: " QWEN4_MOE ").config.constrainedSpeculation)
        let everyType = ToolArgumentGrammar.Setting.models(ToolArgumentGrammar.supportedModelTypes)
        let others: [String?] = ["qwen4_exp", "qwen4_exp_text", "qwen3_5_moe", "qwen3_5", "nemotron_h", nil]
        for type in others {
            // Unset: no default for them, even where the argument grammar's spans are on.
            let unset = apply(modelId: "some/other-build", modelType: type, grammar: everyType)
            #expect(!unset.config.constrainedSpeculation, "\(String(describing: type)) unset")
            #expect(!unset.on.contains(Self.shared), "\(String(describing: type)) unset")
            // The shared `1` is the operator's for every model; the Qwen4 `0` does not touch them.
            let opted = apply(modelId: "some/other-build", modelType: type, shared: "1", qwen4: "0")
            #expect(opted.config.constrainedSpeculation, "\(String(describing: type)) shared 1 + qwen4 0")
        }
        // The listed Qwen3.8 build keeps its default with the Qwen4 switch thrown.
        let qwen38 = apply(modelId: "EigenLabs/Qwen3.8-27B-4bit-mtp", modelType: "qwen3_5", qwen4: "0", grammar: .off)
        #expect(qwen38.config.freeSpanSpeculation && qwen38.config.constrainedSpeculation)
        #expect(qwen38.on == [Self.spans, Self.shared])
    }

    /// The switch is a reviewed Qwen4 kill: forwarded to an installed service
    /// at an off word only, a kernel-class switch that keeps a reviewed
    /// serving profile, on by default.
    @Test func theSwitchIsAReviewedQwen4Kill() throws {
        let entry = try #require(Qwen4KillSwitches.byKey[Self.qwen4])
        #expect(entry.restore == .offWord && entry.onByDefault && !entry.changesCapacity)
        for value in ["0", "off", "false", "no"] {
            #expect(KillSwitchForwardingTests.forwarded(Self.qwen4, value) == value, "\(value)")
        }
        for value in ["1", "on", ""] {
            #expect(KillSwitchForwardingTests.forwarded(Self.qwen4, value) == nil, "\(value)")
        }
        #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(Self.qwen4), "forwarded at its off words only")
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([Self.qwen4: "0"]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([Self.qwen4: "1"]))
    }
}
