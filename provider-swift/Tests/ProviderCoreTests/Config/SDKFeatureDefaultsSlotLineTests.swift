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

    private func apply(grammar: ToolArgumentGrammar.Setting, environment: [String: String] = [:],
                       modelType: String? = "qwen4_moe") -> (on: [String], config: CBv2MTPConfig) {
        var config = CBv2MTPConfig(enabled: true)
        let on = SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: Self.a3b, environment: environment,
            processEnvironment: [:], modelType: modelType, argumentGrammar: grammar)
        return (on, config)
    }

    @Test("the argument grammar turns constraint spans and grammar MTP on for qwen4_moe, and the line names the type")
    func argumentGrammarTurnsSpansOnForQwen4() {
        let held = apply(grammar: .models(["qwen4_moe"]))
        #expect(held.on == [SDKFeatureDefaults.constraintSpansKey, SDKFeatureDefaults.grammarMTPKey])
        #expect(held.config.freeSpanSpeculation, "held rows draft outside call frames")
        #expect(held.config.constrainedSpeculation, "and inside them under the grammar (qwen4GrammarMTPModelTypes)")
        #expect(SDKFeatureDefaults.slotLine(modelId: Self.a3b, modelType: "qwen4_moe", on: held.on)
            == "engine_v2: EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp SDK feature defaults on: "
                + "DARKBLOOM_CONSTRAINT_SPANS, DARKBLOOM_CBV2_MTP_GRAMMAR (model type qwen4_moe)")
        // Its own switch at `0` leaves the frames target-only; the line names spans alone.
        let killed = apply(grammar: .models(["qwen4_moe"]), environment: [SDKFeatureDefaults.qwen4GrammarMTPKey: "0"])
        #expect(killed.on == [SDKFeatureDefaults.constraintSpansKey])
        #expect(killed.config.freeSpanSpeculation && !killed.config.constrainedSpeculation)
    }

    @Test("without the grammar, or with the operator's value, nothing is turned on and no line is due")
    func offOrOperatorSetLeavesItAlone() {
        let off = apply(grammar: .off)
        #expect(off.on.isEmpty)
        #expect(!off.config.freeSpanSpeculation)
        let other = apply(grammar: .models(["qwen3_5"]))
        #expect(other.on.isEmpty, "a type the setting does not cover")
        let operatorSet = apply(grammar: .models(["qwen4_moe"]),
            environment: [SDKFeatureDefaults.constraintSpansKey: "0"])
        #expect(operatorSet.on.isEmpty, "the operator's value wins and the defaults step stays silent")
        let unknownType = apply(grammar: .models(["qwen4_moe"]), modelType: nil)
        #expect(unknownType.on.isEmpty)
    }

    @Test("a slot without a model type keeps the earlier line")
    func lineWithoutModelType() {
        #expect(SDKFeatureDefaults.slotLine(modelId: "m", modelType: nil, on: ["A", "B"])
            == "engine_v2: m SDK feature defaults on: A, B")
    }
}
