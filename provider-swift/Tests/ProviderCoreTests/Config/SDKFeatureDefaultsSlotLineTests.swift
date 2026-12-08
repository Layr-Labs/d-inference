import MLXLMCommon
import Testing
@testable import ProviderCore

/// The per-slot load line for the MTP defaults `applyMTPDefaults` turns on.
/// A type-covered default (constraint spans for the argument grammar's model
/// types, Qwen4-35B-A3B's `qwen4_moe` among them) names no build, so only this
/// line shows it; it also goes to the serve log (QUAL s37: the unified-log copy
/// was the only one, and it never reached the serve log).
@Suite("SDK feature defaults: the per-slot load line")
struct SDKFeatureDefaultsSlotLineTests {
    static let a3b = "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"
    /// A3B's stop-string MTP default (`SDKFeatureDefaults.qwen4StopStringMTPKey`)
    /// names exactly this entry while the SDK's process-wide
    /// `DARKBLOOM_MTP_STOP_STRING_ROWS` is not `0` (unset in tests), as
    /// `MTPStopStringRowsSwitchTests` reads it.
    static let stopRows: [String] = CBv2MTPConfig.envStopStringSpeculation ? [MTPStopStringRows.environmentKey] : []

    private func apply(grammar: ToolArgumentGrammar.Setting, environment: [String: String] = [:],
                       modelType: String? = "qwen4_moe", stopStrings: String? = nil) -> (on: [String], config: CBv2MTPConfig) {
        var config = CBv2MTPConfig(enabled: true)
        var environment = environment
        environment[SDKFeatureDefaults.qwen4StopStringMTPKey] = stopStrings
        let on = SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: Self.a3b, environment: environment,
            processEnvironment: [:], modelType: modelType, argumentGrammar: grammar)
        return (on, config)
    }

    @Test("the argument grammar turns constraint spans and grammar MTP on for qwen4_moe, and the line names the type")
    func argumentGrammarTurnsSpansOnForQwen4() {
        let held = apply(grammar: .models(["qwen4_moe"]))
        #expect(held.on == [SDKFeatureDefaults.constraintSpansKey, SDKFeatureDefaults.grammarMTPKey] + Self.stopRows)
        #expect(held.config.freeSpanSpeculation, "held rows draft outside call frames")
        #expect(held.config.constrainedSpeculation, "and inside them under the grammar (qwen4GrammarMTPModelTypes)")
        #expect(SDKFeatureDefaults.slotLine(modelId: Self.a3b, modelType: "qwen4_moe", on: held.on)
            == "engine_v2: EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp SDK feature defaults on: "
                + (["DARKBLOOM_CONSTRAINT_SPANS", "DARKBLOOM_CBV2_MTP_GRAMMAR"] + Self.stopRows).joined(separator: ", ")
                + " (model type qwen4_moe)")
        // Its own switch at `0` leaves the frames target-only; the line names spans alone.
        let killed = apply(grammar: .models(["qwen4_moe"]), environment: [SDKFeatureDefaults.qwen4GrammarMTPKey: "0"])
        #expect(killed.on == [SDKFeatureDefaults.constraintSpansKey] + Self.stopRows)
        #expect(killed.config.freeSpanSpeculation && !killed.config.constrainedSpeculation)
    }

    /// The grammar's cases alone: A3B's stop-string default is switched off here (its own test follows).
    @Test("without the grammar, or with the operator's value, nothing is turned on and no line is due")
    func offOrOperatorSetLeavesItAlone() {
        let off = apply(grammar: .off, stopStrings: "0")
        #expect(off.on.isEmpty)
        #expect(!off.config.freeSpanSpeculation)
        let other = apply(grammar: .models(["qwen3_5"]), stopStrings: "0")
        #expect(other.on.isEmpty, "a type the setting does not cover")
        let operatorSet = apply(grammar: .models(["qwen4_moe"]),
            environment: [SDKFeatureDefaults.constraintSpansKey: "0"], stopStrings: "0")
        #expect(operatorSet.on.isEmpty, "the operator's value wins and the defaults step stays silent")
        let unknownType = apply(grammar: .models(["qwen4_moe"]), modelType: nil)
        #expect(unknownType.on.isEmpty)
    }

    @Test("Qwen4-35B-A3B's stop-string MTP default joins the line by model type, under its own switch")
    func qwen4StopStringDefaultJoinsTheLine() {
        let alone = apply(grammar: .off)
        #expect(alone.on == Self.stopRows, "grammar off: exactly the stop-string entry")
        #expect(alone.config.stopStringSpeculation)
        if !Self.stopRows.isEmpty {
            #expect(SDKFeatureDefaults.slotLine(modelId: Self.a3b, modelType: "qwen4_moe", on: alone.on)
                == "engine_v2: EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp SDK feature defaults on: "
                    + "DARKBLOOM_MTP_STOP_STRING_ROWS (model type qwen4_moe)")
        }
        let killed = apply(grammar: .off, stopStrings: "0")
        #expect(killed.on.isEmpty && !killed.config.stopStringSpeculation, "its own switch at 0: nothing, no line")
    }

    @Test("a slot without a model type keeps the earlier line")
    func lineWithoutModelType() {
        #expect(SDKFeatureDefaults.slotLine(modelId: "m", modelType: nil, on: ["A", "B"])
            == "engine_v2: m SDK feature defaults on: A, B")
    }
}
