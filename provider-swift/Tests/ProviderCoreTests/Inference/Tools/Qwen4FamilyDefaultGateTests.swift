// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The exactness rule: a change that can alter which tokens another family
/// samples is Qwen4-35B-A3B's by default (`Qwen4FamilyDefault`). F31's
/// grammar half (`QwenValueCloseGrammar`: the held frame's watch and the
/// Qwen 3.5 call end guard's frame tracking), the whitespace cap and the fast
/// pending mask are on for `qwen4_moe` / `qwen4_moe_text` unset, off for every
/// other family (Qwen 3.5/3.6/3.8, Nemotron 3.5, Flash-Next) as in build 21,
/// on everywhere at `1`, off everywhere at `0` / `none` / `disabled`. UD-1's
/// reasoning-token count and F-a's heartbeat price narrow to the A3B types.
@Suite("Qwen4-only defaults: other families sample as in build 21")
struct Qwen4FamilyDefaultGateTests {
    private typealias F = StrictToolFixture

    static let qwen4 = ["qwen4_moe", "qwen4_moe_text", " QWEN4_MOE "]
    static let others = ["qwen3_5", "qwen3_5_moe", "nemotron_h", "qwen4_exp", "qwen4_exp_text"]

    @Test func theSettingCoversQwen4UnsetEveryFamilyAtOneAndNoneAtZero() {
        for raw in [nil, "", " ", "qwen3_5_moe", "maybe"] as [String?] {
            let setting = Qwen4FamilyDefault.parse(raw)
            #expect(setting == .defaultTypes, "\(String(describing: raw))")
            for type in Self.qwen4 { #expect(setting.covers(modelType: type), "\(type)") }
            for type in Self.others { #expect(!setting.covers(modelType: type), "\(type)") }
            #expect(!setting.covers(modelType: nil))
        }
        for off in ["0", "off", "false", "no", "none", "disabled", " DISABLED ", "None"] {
            let setting = Qwen4FamilyDefault.parse(off)
            #expect(setting == .off, "\(off)")
            for type in Self.qwen4 + Self.others { #expect(!setting.covers(modelType: type), "\(off) \(type)") }
        }
        for on in ["1", "on", "true", "yes", " ON "] {
            let setting = Qwen4FamilyDefault.parse(on)
            #expect(setting == .everyFamily, "\(on)")
            for type in Self.qwen4 + Self.others { #expect(setting.covers(modelType: type), "\(on) \(type)") }
        }
    }

    /// Each switch reads its own key with that setting and is forwarded.
    @Test func eachSwitchReadsItsKeyAndIsForwarded() {
        let switches: [(String, ([String: String]) -> Qwen4FamilyDefault)] = [
            (QwenValueCloseGrammar.environmentKey, QwenValueCloseGrammar.setting(environment:)),
            (QwenValueCloseFastMask.environmentKey, QwenValueCloseFastMask.setting(environment:)),
            (QwenToolWhitespaceCap.environmentKey, QwenToolWhitespaceCap.setting(environment:)),
        ]
        for (key, setting) in switches {
            #expect(setting([:]) == .defaultTypes, "\(key)")
            #expect(setting([key: "none"]) == .off, "\(key)")
            #expect(setting([key: "1"]) == .everyFamily, "\(key)")
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
        }
        // The SDK's parser switch off turns the grammar half off for A3B too.
        #expect(QwenValueCloseGrammar.covers(modelType: "qwen4_moe", setting: .defaultTypes, valueClose: true))
        #expect(!QwenValueCloseGrammar.covers(modelType: "qwen4_moe", setting: .everyFamily, valueClose: false))
        #expect(!QwenValueCloseGrammar.covers(modelType: "qwen3_5_moe", setting: .defaultTypes, valueClose: true))
        // The whitespace cap by type (no test override).
        #expect(QwenToolWhitespaceCap.covers(modelType: "qwen4_moe_text", setting: .defaultTypes))
        #expect(!QwenToolWhitespaceCap.covers(modelType: "qwen3_5_moe", setting: .defaultTypes))
        #expect(!QwenToolWhitespaceCap.covers(modelType: "qwen4_moe", setting: .off))
        #expect(QwenToolWhitespaceCap.covers(modelType: "nemotron_h", setting: .everyFamily))
    }

    /// Where a held frame is built: A3B's (auto and forced) reads values by the
    /// rule, caps its runs and takes the fast mask; a Qwen 3.5 strict call does
    /// none of it, as in build 21; `1` opts it in, `0` turns A3B off.
    @Test func theHeldFrameFollowsTheModelType() throws {
        func a3b(forced: Bool) throws -> QwenStrictToolConstraint {
            let body = F.body(tools: ToolArgumentGrammarTests.tools,
                              choice: forced ? ToolArgumentGrammarTests.named : nil)
            guard forced else {
                return try #require(try ToolArgumentGrammarTests.constraint(body, modelType: "qwen4_moe"))
            }
            let (request, prepared) = try F.prepared(body, modelType: "qwen4_moe")
            return try #require(QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request,
                tokenizer: F.handle, modelType: "qwen4_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
                promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
                argumentGrammar: ToolArgumentGrammarTests.on))
        }
        func qwen35() throws -> QwenStrictToolConstraint {
            let (request, prepared) = try F.prepared(F.body(tools: F.order), modelType: "qwen3_5_moe")
            return try #require(QwenStrictToolGrammar.constraint(prepared: prepared, request: request, parser: .qwen35,
                tokenizer: F.handle, modelType: "qwen3_5_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
                promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
                runsTokenConstraints: true, setting: .models(["qwen3_5_moe"]), argumentGrammar: .off))
        }
        // Plain structs and Void closures: slot 82's compiler could not type
        // the nested task-local closures returning tuples of labeled tuples.
        struct Flags {
            var valueClose: Bool
            var cap: Bool
            var fast: Bool
        }
        struct Built {
            var auto: Flags
            var forced: Flags
            var qwen35: Flags
        }
        func flags(_ constraint: QwenStrictToolConstraint) -> Flags {
            Flags(valueClose: constraint.closesValuesInContext, cap: constraint.capsWhitespace,
                  fast: constraint.fastValueCloseMask)
        }
        func built(_ setting: Qwen4FamilyDefault) throws -> Built {
            var result: Built?
            try QwenValueCloseGrammar.$override.withValue(setting) { () throws -> Void in
                try QwenValueCloseFastMask.$override.withValue(setting) { () throws -> Void in
                    // The cap's test override decides for every family, so compare by type here.
                    let auto = try a3b(forced: false)
                    let forced = try a3b(forced: true)
                    let other = try qwen35()
                    result = Built(auto: flags(auto), forced: flags(forced), qwen35: flags(other))
                }
            }
            return try #require(result)
        }
        let unset = try built(.defaultTypes)
        #expect(unset.auto.valueClose && unset.forced.valueClose && !unset.qwen35.valueClose)
        #expect(unset.auto.fast && unset.forced.fast && !unset.qwen35.fast)
        let processCap = QwenToolWhitespaceCap.currentInProcess
        #expect(unset.auto.cap == processCap.covers(modelType: "qwen4_moe"))
        #expect(unset.qwen35.cap == processCap.covers(modelType: "qwen3_5_moe"))
        let off = try built(.off)
        #expect(!off.auto.valueClose && !off.forced.valueClose && !off.qwen35.valueClose)
        let every = try built(.everyFamily)
        #expect(every.auto.valueClose && every.qwen35.valueClose && every.qwen35.fast)
    }

    /// The Qwen 3.5 call end guard stays on for forced calls, and unset its
    /// masks are build 21's: a value's first `</parameter>` closes it. With
    /// the rule (`1`) the same walk keeps the frame open past it.
    @Test func theCallEndGuardKeepsBuild21sFrameRuleOnQwen35() throws {
        let tools = #"""
        [{"type":"function","function":{"name":"write_file","parameters":{"type":"object",
          "properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}}]
        """#
        let (request, prepared) = try F.prepared(F.body(tools: tools, choice: #""required""#))
        func make(_ setting: Qwen4FamilyDefault) throws -> QwenCallEndGuardConstraint {
            try QwenValueCloseGrammar.$override.withValue(setting) { () throws -> QwenCallEndGuardConstraint in
                try #require(QwenCallEndGuard.constraint(prepared: prepared, request: request, parser: .qwen35,
                    tokenizer: F.handle, modelType: "qwen3_5_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
                    promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
                    runsTokenConstraints: true, enabled: true))
            }
        }
        let gated = try make(.defaultTypes)
        let opted = try make(.everyFamily)
        #expect(!gated.closesValuesInContext && opted.closesValuesInContext)
        let vocabulary = try JSONAnswerVocabulary.cached(for: F.handle, profile: QwenStrictToolGrammar.profile,
                                                         stopTokenIDs: F.stops)
        let build21 = try QwenCallEndGuardConstraint(vocabulary: vocabulary, mode: .required, startsInReasoning: false,
                                                     closesValuesInContext: false, maxTokens: 512)
        let text = "<tool_call>\n<function=write_file>\n<parameter=path>\nREADME.md\n</parameter>\n"
            + "<parameter=content>\nuse </parameter> to close a parameter\n</parameter>\n</function>\n</tool_call>"
        var states = (gated: gated.initialState, opted: opted.initialState, build21: build21.initialState)
        var differs = false
        for (index, token) in QwenByteTestTokenizer.tokens(text).enumerated() {
            let remaining = 512 - index
            let gatedMask = gated.allowedTokenIDs(state: states.gated, remainingTokens: remaining)
            #expect(gatedMask == build21.allowedTokenIDs(state: states.build21, remainingTokens: remaining),
                    "step \(index)")
            if gatedMask != opted.allowedTokenIDs(state: states.opted, remainingTokens: remaining) { differs = true }
            guard let a = gated.nextState(state: states.gated, tokenID: token),
                  let b = opted.nextState(state: states.opted, tokenID: token),
                  let c = build21.nextState(state: states.build21, tokenID: token) else {
                Issue.record("step \(index) refused")
                return
            }
            states = (a, b, c)
        }
        #expect(differs, "the rule changes some mask on this walk, so the comparison can tell them apart")
    }

    /// `DARKBLOOM_QWEN_VALUE_CLOSE=0` (the SDK's switch, its own off words) turns
    /// the parser half and the provider's grammar half off together on A3B, so
    /// one setting cannot split them; on, both read values by the rule.
    @Test func valueCloseZeroTurnsTheParserAndTheGrammarHalfOffTogether() throws {
        for on in [true, false] {
            let (grammarHalf, note) = try QwenXMLValueClose.$override.withValue(on) {
                () throws -> (Bool, MLXLMCommon.JSONValue?) in
                try QwenValueCloseGrammar.$override.withValue(.defaultTypes) { () throws -> (Bool, MLXLMCommon.JSONValue?) in
                    let constraint = try #require(try ToolArgumentGrammarTests.constraint(
                        F.body(tools: ToolArgumentGrammarTests.tools), modelType: "qwen4_moe"))
                    // Off, the parser reads no call from QUAL's repro (the frame leaks as text), so
                    // parse it here: `QwenValueCloseTests.parsed` requires a call, and a failed
                    // `#require` records an issue even under `try?` (slot 84).
                    let (request, prepared) = try F.prepared(F.body(tools: QwenValueCloseTests.noteTool))
                    let calls = try F.calls(QwenValueCloseTests.repro, request, prepared)
                    return (constraint.closesValuesInContext, calls.first?.function.arguments["note"])
                }
            }
            #expect(grammarHalf == on, "VALUE_CLOSE on: \(on)")
            // On, the whole note; off, no call (the parser closed the value at its first tag).
            let expected: MLXLMCommon.JSONValue? = on ? .string(QwenValueCloseTests.reproNote) : nil
            #expect(note == expected, "VALUE_CLOSE on: \(on)")
        }
    }

    /// UD-1 counts the thought's ids for the A3B types only; Flash-Next re-tokenizes.
    @Test func reasoningTokensFromIDsAreA3BOnly() {
        let signal = EngineV2RequestUsageSignal()
        signal.record(reasoningSpanTokens: 12)
        func count(_ type: String) -> Int? {
            ReasoningTokensFromIDs.$override.withValue(true) { ReasoningTokensFromIDs.count(modelType: type, signal: signal) }
        }
        #expect(count("qwen4_moe") == 12 && count("qwen4_moe_text") == 12)
        #expect(count("qwen4_exp") == nil && count("qwen3_5_moe") == nil)
    }

    /// F-a prices the target auxiliary buffers in the heartbeat for the A3B
    /// types only. Flash-Next declares the same QSA envelope (12 QSA layers)
    /// and reports the bridge's own price, as in build 21.
    @Test func theTruthfulAuxBudgetIsA3BOnly() {
        for type in Self.qwen4 { #expect(TruthfulAuxBudget.covers(modelType: type), "\(type)") }
        for type in Self.others { #expect(!TruthfulAuxBudget.covers(modelType: type), "\(type)") }
        #expect(!TruthfulAuxBudget.covers(modelType: nil))
    }
}
