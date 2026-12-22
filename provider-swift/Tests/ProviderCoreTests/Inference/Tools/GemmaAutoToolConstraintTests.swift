// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// ASCII bytes 0-127 as single tokens, `<eos>` 128, and Gemma 4's three
/// special call tokens: `<|tool_call>` 129, `<tool_call|>` 130 and `<|"|>` 131.
private struct GemmaCallTokensTokenizer: MLXLMCommon.Tokenizer {
    static let specials = [129: "<|tool_call>", 130: "<tool_call|>", 131: "<|\"|>", 132: "é", 133: "e\u{301}"]
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.utf8.map(Int.init) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { id in
            if let special = Self.specials[id] { return special }
            guard id >= 0, id < 128, let scalar = UnicodeScalar(id) else { return "" }
            return String(Character(scalar))
        }.joined()
    }
    func convertTokenToId(_ token: String) -> Int? {
        if token == "<eos>" { return 128 }
        if let special = Self.specials.first(where: { $0.value == token }) { return special.key }
        let bytes = Array(token.utf8)
        return bytes.count == 1 ? Int(bytes[0]) : nil
    }
    func convertIdToToken(_ id: Int) -> String? {
        if id == 128 { return "<eos>" }
        if let special = Self.specials[id] { return special }
        guard id >= 0, id < 128, let scalar = UnicodeScalar(id) else { return nil }
        return String(Character(scalar))
    }
    let bosToken: String? = nil
    let eosToken: String? = "<eos>"
    let unknownToken: String? = nil
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }
}

/// Gemma 4 `auto` tool calls held to their declarations once a call opens
/// (`GemmaAutoToolGrammar`, `GemmaAutoToolConstraint`); thoughts and answers free.
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Gemma auto tool grammar: free until a call opens, then the declared call", .serialized, .toolCallSchemaGuardOff)
struct GemmaAutoToolConstraintTests {
    static let tokenizer = TokenizerHandle(GemmaCallTokensTokenizer(), toolConstraintContractVerified: true)
    static let opener = 129, closer = 130, quote = 131, eos = 128

    static func request(property: String = #"{"type":"string"}"#, choice: String = "auto") throws
        -> (OpenAIChatCompletionRequest, ToolChoicePromptPolicy.Prepared)
    {
        let tools = #","tools":[{"type":"function","function":{"name":"weather","parameters":{"type":"object","properties":{"city":"#
            + property + #"},"required":["city"],"additionalProperties":false}}}]"#
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"max_tokens":128,"tool_choice":""# + choice
            + #"","messages":[{"role":"user","content":"Weather in Paris?"}]"# + tools + "}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        return (request, try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text"))
    }

    static func constraint(property: String = #"{"type":"string"}"#, choice: String = "auto",
                           logprobs: Bool = false, runs: Bool = true, enabled: Bool = true) throws
        -> GemmaAutoToolConstraint?
    {
        let (request, prepared) = try Self.request(property: property, choice: choice)
        return GemmaAutoToolGrammar.constraint(
            prepared: prepared, request: request, tokenizer: Self.tokenizer, modelType: "gemma4_text",
            maxTokens: 128, stopTokenIDs: [Self.eos], logprobs: logprobs, runsTokenConstraints: runs,
            enabled: enabled)
    }

    static func ascii(_ text: String) -> [Int] { text.utf8.map(Int.init) }

    @Test func theSwitchIsOnUnlessSetOffAndReachesTheLaunchdJob() {
        #expect(GemmaAutoToolGrammar.environmentKey == "DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(GemmaAutoToolGrammar.environmentKey))
        for (raw, on) in [(nil, true), ("", true), ("0", false), ("off", false), ("no", false), (" False ", false),
                          ("1", true), (" On ", true), ("true", true), ("YES", true)] as [(String?, Bool)] {
            #expect(GemmaAutoToolGrammar.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[GemmaAutoToolGrammar.environmentKey] == nil {
            #expect(GemmaAutoToolGrammar.enabled)
        }
        for modelType in ["gemma4", "gemma4_text"] {
            #expect(GemmaAutoToolGrammar.covers(modelType: modelType, enabled: true), "\(modelType)")
            #expect(!GemmaAutoToolGrammar.covers(modelType: modelType, enabled: false), "\(modelType)")
        }
        for other in ["diffusion_gemma", "qwen4_moe", Inkling2ModelIdentity.modelType] {
            #expect(!GemmaAutoToolGrammar.covers(modelType: other, enabled: true), "\(other)")
        }
    }

    /// The pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`): under the
    /// guard every `auto` call leaves whole (`ToolCallSchemaGuardTests`).
    @Test func coveredAutoRequestsStreamToolCallDeltasWhileDeclinedRequestsWithhold() throws {
        try ToolCallSchemaGuard.$enabled.withValue(false) { try coveredAutoRequestsStreamWithoutTheGuard() }
    }

    private func coveredAutoRequestsStreamWithoutTheGuard() throws {
        var (coveredReq, coveredPrepared) = try Self.request()
        coveredReq.streamToolCallDeltas = true
        coveredPrepared.clientStreams = true
        coveredPrepared.validatesAutoCallsBeforeStart = true
        let context = ChatTemplateFixContext(modelId: coveredReq.model, modelType: "gemma4_text")
        #expect(GemmaAutoToolGrammar.coversRequest(prepared: coveredPrepared, request: coveredReq, context: context, enabled: true))
        let coveredHandler = try #require(try ToolStreamPreparation.makeHandler(
            request: coveredReq, prepared: coveredPrepared, modelType: "gemma4_text",
            streamToolCalls: true, gemmaAutoToolGrammar: true))
        #expect(coveredHandler.streamsCalls)

        let disabledHandler = try #require(try ToolStreamPreparation.makeHandler(
            request: coveredReq, prepared: coveredPrepared, modelType: "gemma4_text",
            streamToolCalls: true, gemmaAutoToolGrammar: false))
        #expect(!disabledHandler.streamsCalls)

        var (declinedReq, declinedPrepared) = try Self.request(property: #"{"type":"string","format":"date"}"#)
        declinedReq.streamToolCallDeltas = true
        declinedPrepared.clientStreams = true
        declinedPrepared.validatesAutoCallsBeforeStart = true
        #expect(!GemmaAutoToolGrammar.coversRequest(prepared: declinedPrepared, request: declinedReq, context: context, enabled: true))
        let declinedHandler = try #require(try ToolStreamPreparation.makeHandler(
            request: declinedReq, prepared: declinedPrepared, modelType: "gemma4_text",
            streamToolCalls: true, gemmaAutoToolGrammar: true))
        #expect(!declinedHandler.streamsCalls)
    }

    @Test func byteExactTenantIsolation() async throws {
        let key = ToolConstraintFactory.cacheEnvironmentKey
        #expect(ToolConstraintFactory.cacheEnabled(nil))
        #expect(!ToolConstraintFactory.cacheEnabled("0"))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        @Sendable func accepted(_ token: Int, scope: String?) throws -> [Int] {
            let value = token == 132 ? "é" : "e\u{301}"
            let (request, prepared) = try Self.request(property: #"{"type":"string","enum":["\#(value)"]}"#)
            let grammar = try #require(GemmaAutoToolGrammar.constraint(
                prepared: prepared, request: request, tokenizer: Self.tokenizer, modelType: "gemma4_text",
                maxTokens: 128, stopTokenIDs: [Self.eos], logprobs: false, runsTokenConstraints: true,
                enabled: true, cacheScope: scope))
            var state = grammar.initialState
            for id in [Self.opener] + Self.ascii("call:weather{city:") + [Self.quote] {
                state = try #require(grammar.nextState(state: state, tokenID: id))
            }
            // nextState deliberately releases a refused token; the sampler
            // decides from the allowed set before attempting the transition.
            let allowed = grammar.allowedTokenIDs(state: state, remainingTokens: 64)
            return [132, 133].filter(allowed.contains)
        }
        ToolConstraintFactory.resetToolCacheForTesting()
        for id in [132, 133] { #expect(try accepted(id, scope: nil) == [id]) }
        #expect(ToolConstraintFactory.constraintCacheStatsForTesting.toolMisses == 0)
        for tenant in ["a", "b"] {
            for id in tenant == "a" ? [132, 133] : [133, 132] {
                #expect(try accepted(id, scope: tenant) == [id])
            }
        }
        #expect(ToolConstraintFactory.constraintCacheStatsForTesting.toolMisses == 4)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<64 {
                group.addTask {
                    let id = 132 + i % 2
                    let actual = try accepted(id, scope: i % 4 < 2 ? "a" : "b")
                    #expect(actual == [id])
                }
            }
            try await group.waitForAll()
        }
        #expect(ToolConstraintFactory.constraintCacheStatsForTesting.toolHits == 64)
    }

    @Test func compiledGemmaToolConstraintLRUCacheReusesImmutableSeedWithFreshInstances() throws {
        ToolConstraintFactory.resetToolCacheForTesting()
        let (reqA, prepA) = try Self.request(choice: "auto")
        let first = try #require(GemmaAutoToolGrammar.constraint(
            prepared: prepA, request: reqA, tokenizer: Self.tokenizer, modelType: "gemma4_text",
            maxTokens: 1024, stopTokenIDs: [Self.eos], logprobs: false, runsTokenConstraints: true, enabled: true, cacheScope: "test"))
        let second = try #require(GemmaAutoToolGrammar.constraint(
            prepared: prepA, request: reqA, tokenizer: Self.tokenizer, modelType: "gemma4_text",
            maxTokens: 2048, stopTokenIDs: [Self.eos], logprobs: false, runsTokenConstraints: true, enabled: true, cacheScope: "test"))
        #expect(first !== second)
        #expect(first.maxTokens == 1024)
        #expect(second.maxTokens == 2048)
        let afterAuto = ToolConstraintFactory.constraintCacheStatsForTesting
        #expect(afterAuto.toolMisses == 1 && afterAuto.toolHits == 1)
        // Exact budget validation still refuses a request whose maxTokens cannot
        // complete the envelope even when the immutable seed is already cached.
        #expect(GemmaAutoToolGrammar.constraint(
            prepared: prepA, request: reqA, tokenizer: Self.tokenizer, modelType: "gemma4_text",
            maxTokens: 1, stopTokenIDs: [Self.eos], logprobs: false, runsTokenConstraints: true, enabled: true, cacheScope: "test") == nil)

        // Forced tool calls also reuse the compiled seed while returning fresh
        // isolated instances (no shared mutable state or lock contention).
        let (forcedReq, forcedPrep) = try Self.request(choice: "required")
        let forced1 = try #require(try ToolConstraintFactory.make(
            prepared: forcedPrep, request: forcedReq, tokenizer: Self.tokenizer,
            modelContext: .init(modelId: forcedReq.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128, stopTokenIDs: [Self.eos], cacheScope: "test") as? GemmaToolCallTokenConstraint)
        let forced2 = try #require(try ToolConstraintFactory.make(
            prepared: forcedPrep, request: forcedReq, tokenizer: Self.tokenizer,
            modelContext: .init(modelId: forcedReq.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128, stopTokenIDs: [Self.eos], cacheScope: "test") as? GemmaToolCallTokenConstraint)
        #expect(forced1 !== forced2)
        let afterForced = ToolConstraintFactory.constraintCacheStatsForTesting
        #expect(afterForced.toolHits >= 2)
        // Distinct tokenizer handle identity must miss and compile fresh.
        let otherTokenizer = TokenizerHandle(GemmaCallTokensTokenizer(), toolConstraintContractVerified: true)
        let beforeOther = ToolConstraintFactory.constraintCacheStatsForTesting.toolMisses
        _ = try #require(try ToolConstraintFactory.make(
            prepared: forcedPrep, request: forcedReq, tokenizer: otherTokenizer,
            modelContext: .init(modelId: forcedReq.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128, stopTokenIDs: [Self.eos], cacheScope: "test") as? GemmaToolCallTokenConstraint)
        #expect(ToolConstraintFactory.constraintCacheStatsForTesting.toolMisses == beforeOther + 1)
    }

    /// The thought and the answer are free (unmasked) spans; the opener enters
    /// the declared call, which ends with the stop.
    @Test func aCallIsHeldToItsDeclarationOnceItOpens() throws {
        let constraint = try #require(try Self.constraint())
        var state = constraint.initialState
        #expect(constraint.leavesUnmasked(state: state) && constraint.isFreeSpan(state: state))
        for token in Self.ascii("<|channel>thought\nLet me check.<channel|>") {
            #expect(constraint.isFreeSpanContinuation(state: state, tokenID: token))
            state = try #require(constraint.nextState(state: state, tokenID: token))
            #expect(state == GemmaAutoToolConstraint.free)
        }
        #expect(!constraint.isFreeSpanContinuation(state: state, tokenID: Self.opener))
        #expect(!constraint.isFreeSpanContinuation(state: state, tokenID: Self.eos))
        state = try #require(constraint.nextState(state: state, tokenID: Self.opener))
        #expect(!constraint.leavesUnmasked(state: state) && !constraint.isFreeSpan(state: state))
        let call = Self.ascii("call:weather{city:") + [Self.quote] + Self.ascii("Paris") + [Self.quote]
            + Self.ascii("}") + [Self.closer]
        for token in call {
            #expect(constraint.allowedTokenIDs(state: state, remainingTokens: 64).contains(token), "\(token)")
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(constraint.allowedTokenIDs(state: state, remainingTokens: 8).contains(Self.eos))
        #expect(constraint.nextState(state: state, tokenID: Self.eos) == -1)
    }

    /// Once a call opens, an undeclared name and an undeclared parameter are masked.
    @Test func anUndeclaredNameOrParameterIsMasked() throws {
        let constraint = try #require(try Self.constraint())
        var state = try #require(constraint.nextState(state: constraint.initialState, tokenID: Self.opener))
        for token in Self.ascii("call:") {
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(!constraint.allowedTokenIDs(state: state, remainingTokens: 64).contains(Self.ascii("x")[0]))
        for token in Self.ascii("weather{") {
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(!constraint.allowedTokenIDs(state: state, remainingTokens: 64).contains(Self.ascii("z")[0]))
    }

    /// The call grammar never closes a call early for the budget: the mask is
    /// the same at 1 token left as at 64, and cacheable by state.
    @Test func theBudgetNeverClosesACallEarly() throws {
        let constraint = try #require(try Self.constraint())
        var state = try #require(constraint.nextState(state: constraint.initialState, tokenID: Self.opener))
        for token in Self.ascii("call:weather{city:") + [Self.quote] + Self.ascii("Pa") {
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(constraint.allowedTokenIDs(state: state, remainingTokens: 1)
            == constraint.allowedTokenIDs(state: state, remainingTokens: 64))
        #expect(constraint.maskCacheKey(state: state, remainingTokens: 5) == state)
        #expect(constraint.maskCacheKey(state: GemmaAutoToolConstraint.free, remainingTokens: 5) == nil)
    }

    /// A request the grammar declines is served exactly as before (nil).
    @Test func aDeclinedRequestKeepsTodaysCalls() throws {
        #expect(try Self.constraint(property: #"{"type":"string","format":"date"}"#) == nil, "format")
        #expect(try Self.constraint(property: #"{"type":"string","pattern":"^[a-z]+$"}"#) == nil, "pattern")
        #expect(try Self.constraint(enabled: false) == nil, "the switch off")
        #expect(try Self.constraint(choice: "required") == nil, "a forced choice keeps its own grammar")
        #expect(try Self.constraint(logprobs: true) == nil, "logprobs")
        #expect(try Self.constraint(runs: false) == nil, "a cluster pair or native-tracked engine")
    }

    /// With the switch on, a Gemma 4 slot turns constraint spans on, so the free
    /// thought and answer draft; off, nothing changes. Grammar MTP stays off
    /// (Gemma builds are not grammar builds), and a Gemma JSON answer is not a
    /// free-span constraint, so its rows are unchanged: the spans reach only
    /// this grammar's rows.
    @Test func theSlotDraftsTheFreeSpansOnlyWithTheSwitchOn() {
        func apply(_ on: Bool, modelType: String?) -> CBv2MTPConfig {
            var config = CBv2MTPConfig(enabled: true)
            SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: "gemma-4-26b-qat-4bit", environment: [:],
                processEnvironment: [:], gemmaGrammarSpans: on, modelType: modelType, argumentGrammar: .off)
            return config
        }
        #expect(apply(true, modelType: "gemma4_text").freeSpanSpeculation)
        #expect(apply(true, modelType: "gemma4").freeSpanSpeculation)
        #expect(!apply(true, modelType: "gemma4_text").constrainedSpeculation)
        #expect(!apply(false, modelType: "gemma4_text").freeSpanSpeculation)
        #expect(!apply(true, modelType: "qwen3_5").freeSpanSpeculation)
        #expect((GemmaJSONAnswerConstraint.self as Any as? any CBv2FreeSpanTokenConstraint.Type) == nil)
        #expect((GemmaAutoToolConstraint.self as Any as? any CBv2FreeSpanTokenConstraint.Type) != nil)
    }

    /// Chained decode stays on: the call grammar's pure path gives the same set
    /// as its interning path, state by state, and the constraint opts in.
    @Test func theAllowedSetsAreChainSafe() throws {
        let constraint = try #require(try Self.constraint())
        #expect(constraint.allowsChainedDecode)
        let (request, _) = try Self.request(choice: "required")
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text")
        let built = try ToolConstraintFactory.make(
            prepared: prepared, request: request, tokenizer: Self.tokenizer,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128, stopTokenIDs: [Self.eos])
        let call = try #require(built as? GemmaToolCallTokenConstraint)
        var state = call.initialState
        for token in [Self.opener] + Self.ascii("call:weather{city:") + [Self.quote] + Self.ascii("Pa") {
            #expect(call.pureAllowedTokenIDs(state: state) == call.unbudgetedAllowedTokenIDs(state: state), "\(token)")
            state = try #require(call.nextState(state: state, tokenID: token))
        }
        #expect(call.pureAllowedTokenIDs(state: state) == call.unbudgetedAllowedTokenIDs(state: state))
    }
}
