// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// `ToolArgumentGrammar` on native Qwen4: every `auto` call frame held to the
/// declared tools (name, parameters, required, widened values), while
/// reasoning and text outside calls are left unmasked, exactly as without the
/// grammar.
@Suite("Tool-call argument grammar: Qwen4")
struct ToolArgumentGrammarTests {
    private typealias F = StrictToolFixture
    static let on = ToolArgumentGrammar.Setting.models(ToolArgumentGrammar.qwen4ModelTypes)
    /// `F.order` without `strict`: the grammar holds every tool, not only strict ones.
    static let tools = F.order.replacingOccurrences(of: #""strict":true,"#, with: "")
    static let currency = #"""
    [{"type":"function","function":{"name":"convert_currency","parameters":{"type":"object",
      "properties":{"amount":{"type":"number","minimum":0},
                    "from":{"type":"string","pattern":"^[A-Z]{3}$"},"to":{"type":"string","pattern":"^[A-Z]{3}$"}},
      "required":["amount","from","to"]}}}]
    """#

    static func constraint(_ body: String, modelType: String = "qwen4_moe", thinking: Bool = false,
                           argumentGrammar: ToolArgumentGrammar.Setting = on) throws -> QwenStrictToolConstraint? {
        let (request, prepared) = try F.prepared(body, modelType: modelType)
        return QwenStrictToolGrammar.constraint(prepared: prepared, request: request, parser: .qwen35,
            tokenizer: F.handle, modelType: modelType, defaultMaxTokens: 512, stopTokenIDs: F.stops,
            promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: thinking)),
            runsTokenConstraints: true, setting: .off, argumentGrammar: argumentGrammar)
    }

    static func call(_ name: String, _ parameters: [(String, String)], close: Bool = true) -> String {
        "<tool_call>\n<function=\(name)>\n" + parameters.map { "<parameter=\($0.0)>\n\($0.1)\n</parameter>\n" }.joined()
            + (close ? "</function>\n</tool_call>" : "")
    }

    // MARK: - The switch

    @Test func theSwitchHoldsQwen4UnlessSetAndNamesTheSupportedTypes() {
        #expect(ToolArgumentGrammar.setting(environment: [:]) == .models(["qwen4_moe", "qwen4_moe_text"]))
        #expect(ToolArgumentGrammar.setting(environment: [ToolArgumentGrammar.environmentKey: " "])
            == .models(ToolArgumentGrammar.defaultModelTypes))
        for off in ["0", "off", "false", "no", "none", "disabled", " OFF "] {
            #expect(ToolArgumentGrammar.setting(environment: [ToolArgumentGrammar.environmentKey: off]) == .off)
        }
        for on in ["1", "on", "true", "yes"] {
            #expect(ToolArgumentGrammar.setting(environment: [ToolArgumentGrammar.environmentKey: on])
                == .models(ToolArgumentGrammar.supportedModelTypes))
        }
        #expect(ToolArgumentGrammar.setting(environment: [ToolArgumentGrammar.environmentKey: "qwen4_moe, gemma4"])
            == .models(["qwen4_moe"]))
        #expect(ToolArgumentGrammar.covers(modelType: "QWEN4_MOE", setting: Self.on))
        #expect(!ToolArgumentGrammar.covers(modelType: "qwen3_5_moe", setting: Self.on))
        #expect(!ToolArgumentGrammar.covers(modelType: "qwen4_moe", setting: .off))
        let key = ToolArgumentGrammar.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "on", "UNRELATED": "x"]) == [key: "on"])
    }

    @Test func offOrAnotherTypeLeavesQwen4CallsUnconstrained() throws {
        let body = F.body(tools: Self.tools)
        #expect(try Self.constraint(body, argumentGrammar: .off) == nil)
        #expect(try Self.constraint(body, argumentGrammar: .models(["qwen4_exp"])) == nil)
        #expect(try Self.constraint(body) != nil)
        // Forced choices keep their own path.
        #expect(try Self.constraint(F.body(tools: Self.tools, choice: #""required""#)) == nil)
    }

    // MARK: - The frame

    @Test func aCallFrameIsHeldToTheDeclaration() throws {
        let constraint = try #require(try Self.constraint(F.body(tools: Self.tools)))
        #expect(F.walk(F.validOrder, constraint) != nil)
        // An undeclared function, an undeclared parameter.
        #expect(F.walk("<tool_call>\n<function=delete_all>", constraint) == nil)
        #expect(F.walk("<tool_call>\n<function=get_time>\n<parameter=zone>", constraint) == nil)
        // A required parameter missing before the close.
        #expect(F.walk("<tool_call>\n<function=get_time>\n</function>", constraint) == nil)
        // A value of another type, an enum miss.
        #expect(F.walk(Self.call("place_order", [("count", "three")], close: false), constraint) == nil)
        #expect(F.walk(Self.call("place_order", [("unit", "kelvin")], close: false), constraint) == nil)
    }

    /// Assertions the grammar cannot spell are dropped, never refused: a
    /// negative amount and a lowercase code are admitted (validation still
    /// sees them); the types and required keys still hold.
    @Test func unspellableAssertionsWidenTheGrammar() throws {
        let constraint = try #require(try Self.constraint(F.body(tools: Self.currency)))
        #expect(F.walk(Self.call("convert_currency", [("amount", "-5"), ("from", "usd"), ("to", "EUR")]), constraint)
            != nil)
        #expect(F.walk(Self.call("convert_currency", [("amount", "abc")], close: false), constraint) == nil)
        #expect(F.walk(Self.call("convert_currency", [("amount", "5")]), constraint) == nil)
    }

    // MARK: - Outside calls

    /// Reasoning and text, with or without a partial marker in them, are left
    /// unmasked; a call frame is not.
    @Test func reasoningAndTextAreUnmaskedAndFramesAreNot() throws {
        for thinking in [false, true] {
            let constraint = try #require(try Self.constraint(F.body(tools: Self.tools), thinking: thinking))
            #expect(constraint.leavesUnmasked(state: constraint.initialState))
            let prefix = thinking ? "Mentioning <tool_call>\n<function=x> in a thought.</think>\n\n" : ""
            for text in ["a < b", "Here is <tool", "<b>bold</b> and <tool_cal"] {
                let state = try #require(F.walk(prefix + text, constraint), "\(text)")
                #expect(constraint.leavesUnmasked(state: state), "\(thinking) \(text)")
            }
            let opened = try #require(F.walk(prefix + "<tool_call>\n<function=", constraint))
            #expect(!constraint.leavesUnmasked(state: opened))
            let inValue = try #require(F.walk(prefix + Self.call("get_time", [("city", "Ro")], close: false)
                .replacingOccurrences(of: "\n</parameter>\n", with: ""), constraint))
            #expect(!constraint.leavesUnmasked(state: inValue))
            let closed = try #require(F.walk(prefix + Self.call("get_time", [("city", "Rome")]), constraint))
            #expect(constraint.leavesUnmasked(state: closed))
        }
        // Off, every state is masked as before.
        let strict = try #require(try QwenStrictToolGrammar.constraint(
            prepared: F.prepared(F.body(tools: F.order), modelType: "qwen3_5").1,
            request: F.prepared(F.body(tools: F.order), modelType: "qwen3_5").0, parser: .qwen35,
            tokenizer: F.handle, modelType: "qwen3_5", defaultMaxTokens: 512, stopTokenIDs: F.stops,
            promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
            runsTokenConstraints: true, setting: F.qwenTypes, argumentGrammar: .off))
        #expect(!strict.leavesUnmasked(state: strict.initialState))
    }

    /// An unmasked state accepts every token id: one the old mask refused
    /// (an added token outside the pinned pieces) can now be sampled and must
    /// not fail the request.
    @Test func everyIDIsAcceptedFromAnUnmaskedState() throws {
        let constraint = try #require(try Self.constraint(F.body(tools: Self.tools), thinking: true))
        let reasoning = constraint.initialState
        let partial = try #require(F.walk("I may use <tool", constraint))
        let text = try #require(F.walk("Done.</think>\n\nAnswer <b", constraint))
        let afterCall = try #require(F.walk("</think>\n\n" + Self.call("get_time", [("city", "Rome")]), constraint))
        for state in [reasoning, partial, text, afterCall] {
            #expect(constraint.leavesUnmasked(state: state))
            for id in 0 ..< 248_400 {
                guard let next = constraint.nextState(state: state, tokenID: id) else {
                    Issue.record("state \(state) refused id \(id)")
                    break
                }
                if F.stops.contains(id) { #expect(next == -1) }
            }
        }
    }

    /// Unmasked text can always open another call: with
    /// `parallel_tool_calls: false` the second frame is held like the first,
    /// and the first call is kept, as without the grammar.
    @Test func aSecondCallStaysPossibleWithoutParallelCalls() throws {
        let constraint = try #require(try Self.constraint(F.body(tools: Self.tools, parallel: false)))
        let first = Self.call("get_time", [("city", "Rome")])
        let state = try #require(F.walk(first + "\n", constraint))
        #expect(constraint.leavesUnmasked(state: state))
        #expect(F.walk(first + "\n" + Self.call("get_time", [("city", "Oslo")]), constraint) != nil)
    }

    /// Two builds from the same request (a cold and a warm process) admit
    /// exactly the same tokens at every state of an answer.
    @Test func buildsAreDeterministic() throws {
        let body = F.body(tools: Self.tools)
        let first = try #require(try Self.constraint(body))
        let second = try #require(try Self.constraint(body))
        var a = first.initialState, b = second.initialState
        for token in QwenByteTestTokenizer.tokens("Sure.\n" + F.validOrder) {
            #expect(first.leavesUnmasked(state: a) == second.leavesUnmasked(state: b))
            #expect(first.allowedTokenIDs(state: a, remainingTokens: 400)
                == second.allowedTokenIDs(state: b, remainingTokens: 400))
            a = try #require(first.nextState(state: a, tokenID: token))
            b = try #require(second.nextState(state: b, tokenID: token))
        }
    }

    // MARK: - Forced choices

    static func forced(_ choice: String, thinking: Bool = false, parallel: Bool? = nil,
                       argumentGrammar: ToolArgumentGrammar.Setting = on) throws -> QwenStrictToolConstraint? {
        let (request, prepared) = try F.prepared(F.body(tools: Self.tools, choice: choice, parallel: parallel),
                                                 modelType: "qwen4_moe")
        return QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request, tokenizer: F.handle,
            modelType: "qwen4_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
            promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: thinking)),
            argumentGrammar: argumentGrammar)
    }

    static let named = #"{"type":"function","function":{"name":"get_time"}}"#
    static let imEnd = 248046

    /// `required` and named: framing whitespace and call frames only, held to
    /// the declaration, and an end only after a call; reasoning stays free
    /// but cannot end the answer.
    @Test func aForcedChoiceAdmitsOnlyDeclaredCalls() throws {
        #expect(try Self.forced(#""required""#, argumentGrammar: .off) == nil)
        #expect(try Self.forced(#""auto""#) == nil)
        let required = try #require(try Self.forced(#""required""#))
        #expect(!required.leavesUnmasked(state: required.initialState))
        #expect(!required.isFreeSpan(state: required.initialState))
        #expect(!required.allowedTokenIDs(state: required.initialState, remainingTokens: 400).contains(Self.imEnd))
        #expect(F.walk("Sure, calling it.", required) == nil)
        #expect(F.walk("<tool_call>{\"name\"", required) == nil)
        #expect(F.walk("<tool_call>\nhello", required) == nil)
        #expect(F.walk("<tool_call>\n<function=delete_all>", required) == nil)
        let called = try #require(F.walk("\n" + Self.call("get_time", [("city", "Rome")]), required))
        #expect(required.allowedTokenIDs(state: called, remainingTokens: 400).contains(Self.imEnd))
        #expect(required.nextState(state: called, tokenID: Self.imEnd) == -1)
        #expect(F.walk(Self.call("get_time", [("city", "Rome")]) + "\nDone.", required) == nil)
        #expect(F.walk(F.validOrder, required) != nil)

        let named = try #require(try Self.forced(Self.named))
        #expect(F.walk(Self.call("get_time", [("city", "Rome")]), named) != nil)
        #expect(F.walk("<tool_call>\n<function=place_order>", named) == nil)

        let thinking = try #require(try Self.forced(#""required""#, thinking: true))
        #expect(thinking.isFreeSpan(state: thinking.initialState))
        #expect(!thinking.allowedTokenIDs(state: thinking.initialState, remainingTokens: 400).contains(Self.imEnd))
        let thought = try #require(F.walk("I should call get_time.</think>\n\n", thinking))
        #expect(!thinking.allowedTokenIDs(state: thought, remainingTokens: 400).contains(Self.imEnd))
        #expect(F.walk("I should call get_time.</think>\n\nOK", thinking) == nil)
        #expect(F.walk("I should call get_time.</think>\n\n" + Self.call("get_time", [("city", "Rome")]), thinking)
            != nil)

        let single = try #require(try Self.forced(#""required""#, parallel: false))
        let first = Self.call("get_time", [("city", "Rome")])
        #expect(F.walk(first + "\n", single) != nil)
        #expect(F.walk(first + "\n<tool_call>", single) == nil)
        let parallel = try #require(try Self.forced(#""required""#))
        #expect(F.walk(first + "\n" + Self.call("get_time", [("city", "Oslo")]), parallel) != nil)
    }

    // MARK: - MTP

    /// A held tool request's reasoning and text draft (constraint spans), and
    /// on Qwen4-35B-A3B its frames draft too under grammar-aware MTP by default
    /// (`DARKBLOOM_QWEN4_MTP_GRAMMAR`); `0` keeps the frames target-only.
    @Test func heldQwen4BuildsDraftThroughTheirSpans() {
        var config = CBv2MTPConfig(enabled: true)
        SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: "eigenlabs/qwen4-35b-a3b-mlx-4bit-mtp",
            environment: [:], processEnvironment: [:], modelType: "qwen4_moe", argumentGrammar: Self.on)
        #expect(config.freeSpanSpeculation && config.constrainedSpeculation)
        var targetOnly = CBv2MTPConfig(enabled: true)
        SDKFeatureDefaults.applyMTPDefaults(to: &targetOnly, modelId: "eigenlabs/qwen4-35b-a3b-mlx-4bit-mtp",
            environment: [SDKFeatureDefaults.qwen4GrammarMTPKey: "0"], processEnvironment: [:],
            modelType: "qwen4_moe", argumentGrammar: Self.on)
        #expect(targetOnly.freeSpanSpeculation && !targetOnly.constrainedSpeculation)
        var off = CBv2MTPConfig(enabled: true)
        SDKFeatureDefaults.applyMTPDefaults(to: &off, modelId: "eigenlabs/qwen4-35b-a3b-mlx-4bit-mtp",
            environment: [:], processEnvironment: [:], modelType: "qwen4_moe", argumentGrammar: .off)
        #expect(!off.freeSpanSpeculation)
    }
}
