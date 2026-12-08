// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// `ToolArgumentGrammar` on the Qwen 3.5 template family (Qwen 3.5, 3.6, 3.8)
/// and Nemotron 3.5 Lightning: every `auto` call held, `required` and named
/// calls held with a call required. A request the call grammar did not hold
/// before leaves text outside calls unmasked; one it held keeps its masks, so
/// the output before a frame is what it was with the switch off.
@Suite("Tool-call argument grammar: Qwen 3.5 family and Nemotron")
struct ToolArgumentGrammarFamiliesTests {
    private typealias F = StrictToolFixture
    private typealias N = NemotronToolFixture
    static let on = ToolArgumentGrammar.setting(environment: [ToolArgumentGrammar.environmentKey: "on"])
    /// `F.order` without `strict`.
    static let tools = F.order.replacingOccurrences(of: #""strict":true,"#, with: "")
    /// A Qwen 3.6 build the strict grammar does not take by default.
    static let qwen36 = "EigenLabs/Qwen3.6-35B-A3B-MLX-4bit"

    static func qwen(_ body: String, modelType: String = "qwen3_5_moe", setting: QwenStrictToolGrammar.Setting = .off,
                     argumentGrammar: ToolArgumentGrammar.Setting = on) throws -> QwenStrictToolConstraint? {
        let (request, prepared) = try F.prepared(body, modelType: modelType)
        return QwenStrictToolGrammar.constraint(prepared: prepared, request: request, parser: .qwen35,
            tokenizer: F.handle, modelType: modelType, defaultMaxTokens: 512, stopTokenIDs: F.stops,
            promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
            runsTokenConstraints: true, setting: setting, argumentGrammar: argumentGrammar)
    }

    static func nemotron(_ body: String, argumentGrammar: ToolArgumentGrammar.Setting = on, nemotron: Bool = true)
        throws -> QwenStrictToolConstraint? {
        let (request, prepared) = try N.prepared(body)
        return QwenStrictToolGrammar.constraint(prepared: prepared, request: request, parser: .nemotron,
            tokenizer: N.handle, modelType: "nemotron_h", defaultMaxTokens: 512, stopTokenIDs: N.stops,
            promptTokens: NemotronByteTestTokenizer.tokens(NemotronByteTestTokenizer.prompt(thinking: false)),
            runsTokenConstraints: true, nemotron: nemotron, argumentGrammar: argumentGrammar)
    }

    @Test func onNamesEverySupportedTypeAndAListNamesSome() {
        let key = ToolArgumentGrammar.environmentKey
        #expect(Self.on == .models(ToolArgumentGrammar.supportedModelTypes))
        for type in ["qwen4_moe", "qwen4_exp", "qwen3_5", "qwen3_5_moe", "nemotron_h"] {
            #expect(ToolArgumentGrammar.covers(modelType: type, setting: Self.on), "\(type)")
        }
        #expect(!ToolArgumentGrammar.covers(modelType: "gemma4", setting: Self.on))
        #expect(ToolArgumentGrammar.setting(environment: [key: "qwen3_5_moe,nemotron_h,gemma4"])
            == .models(["qwen3_5_moe", "nemotron_h"]))
    }

    /// A non-`strict` request the strict grammar never held: off it is free,
    /// on its frames are held and everything outside them is unmasked.
    @Test func qwen35AutoCallsAreHeldAndTextStaysUnmasked() throws {
        let body = F.body(tools: Self.tools, model: Self.qwen36)
        #expect(try Self.qwen(body, argumentGrammar: .off) == nil)
        #expect(try Self.qwen(body, argumentGrammar: .models(["qwen3_5"])) == nil)
        let constraint = try #require(try Self.qwen(body))
        #expect(constraint.leavesUnmasked(state: constraint.initialState))
        #expect(F.walk(F.validOrder, constraint) != nil)
        #expect(F.walk("<tool_call>\n<function=delete_all>", constraint) == nil)
        #expect(F.walk("<tool_call>\n<function=get_time>\n</function>", constraint) == nil)
        let text = try #require(F.walk("Partial <tool", constraint))
        #expect(constraint.leavesUnmasked(state: text))
    }

    /// A `strict` request the strict grammar already held keeps its masks
    /// outside calls (the same output before a frame as with the switch
    /// off), and now holds every tool leniently.
    @Test func aRequestTheStrictGrammarHeldKeepsItsMasks() throws {
        let body = F.body(tools: F.order)
        let before = try #require(try Self.qwen(body, modelType: "qwen3_5", setting: F.qwenTypes, argumentGrammar: .off))
        let after = try #require(try Self.qwen(body, modelType: "qwen3_5", setting: F.qwenTypes))
        #expect(!after.leavesUnmasked(state: after.initialState))
        #expect(after.allowedTokenIDs(state: after.initialState, remainingTokens: 400)
            == before.allowedTokenIDs(state: before.initialState, remainingTokens: 400))
        #expect(F.walk(F.validOrder, after) != nil)
    }

    /// Nemotron 3.5 Lightning already holds every `auto` call: the switch
    /// leaves that constraint as it was, and other Nemotron builds free.
    @Test func nemotronAutoCallsAreUnchanged() throws {
        let body = N.body()
        let before = try #require(try Self.nemotron(body, argumentGrammar: .off))
        let after = try #require(try Self.nemotron(body))
        #expect(!after.leavesUnmasked(state: after.initialState))
        #expect(after.allowedTokenIDs(state: after.initialState, remainingTokens: 400)
            == before.allowedTokenIDs(state: before.initialState, remainingTokens: 400))
        #expect(try Self.nemotron(N.body(model: "nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B")) == nil)
        // With Lightning's own grammar off, the switch still holds its frames,
        // leaving text unmasked.
        let unmasked = try #require(try Self.nemotron(body, nemotron: false))
        #expect(unmasked.leavesUnmasked(state: unmasked.initialState))
        #expect(!N.allows("<tool_call>\n<function=drag>\n", unmasked, after: ""))
    }

    // MARK: - Forced choices

    static func forcedQwen(_ choice: String, argumentGrammar: ToolArgumentGrammar.Setting = on) throws
        -> QwenStrictToolConstraint? {
        let (request, prepared) = try F.prepared(F.body(tools: Self.tools, choice: choice, model: Self.qwen36),
                                                 modelType: "qwen3_5_moe")
        return QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request, parser: .qwen35,
            tokenizer: F.handle, modelType: "qwen3_5_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
            promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
            argumentGrammar: argumentGrammar)
    }

    @Test func forcedQwen35CallsAreHeld() throws {
        #expect(try Self.forcedQwen(#""required""#, argumentGrammar: .off) == nil)
        let required = try #require(try Self.forcedQwen(#""required""#))
        #expect(!required.leavesUnmasked(state: required.initialState))
        #expect(F.walk("Sure.", required) == nil)
        #expect(F.walk("<tool_call>\n<function=delete_all>", required) == nil)
        let called = try #require(F.walk("<tool_call>\n<function=get_time>\n<parameter=city>\nRome\n</parameter>\n"
            + "</function>\n</tool_call>", required))
        #expect(required.nextState(state: called, tokenID: 248046) == -1)
        let named = try #require(try Self.forcedQwen(#"{"type":"function","function":{"name":"get_time"}}"#))
        #expect(F.walk("<tool_call>\n<function=place_order>", named) == nil)
        #expect(F.walk("<tool_call>\n<function=get_time>", named) != nil)
    }

    @Test func forcedNemotronCallsAreHeld() throws {
        func forced(_ model: String = N.model, argumentGrammar: ToolArgumentGrammar.Setting = Self.on) throws
            -> QwenStrictToolConstraint? {
            let body = String(N.body(model: model).dropLast()) + #","tool_choice":"required"}"#
            let (request, prepared) = try N.prepared(body)
            return QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request, parser: .nemotron,
                tokenizer: N.handle, modelType: "nemotron_h", defaultMaxTokens: 512, stopTokenIDs: N.stops,
                promptTokens: NemotronByteTestTokenizer.tokens(NemotronByteTestTokenizer.prompt(thinking: false)),
                argumentGrammar: argumentGrammar)
        }
        #expect(try forced(argumentGrammar: .off) == nil)
        #expect(try forced("nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B") == nil)
        let constraint = try #require(try forced())
        #expect(N.walk("I will take a screenshot.", constraint) == nil)
        #expect(!N.allows("<tool_call>\n<function=drag>\n", constraint, after: ""))
        let call = "<tool_call>\n<function=computer>\n<parameter=action>\nscreenshot\n</parameter>\n"
            + "</function>\n</tool_call>\n"
        let end = try #require(N.walk(call, constraint))
        #expect(constraint.nextState(state: end, tokenID: N.imEnd) == -1)
        #expect(constraint.nextState(state: constraint.initialState, tokenID: N.imEnd) == nil)
    }
}
