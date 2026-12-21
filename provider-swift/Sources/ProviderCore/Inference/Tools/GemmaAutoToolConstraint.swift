// Copyright © 2026 Eigen Labs.
//
// `tool_choice` `auto` for Gemma 4 (`gemma4`, `gemma4_text`), held in the
// sampler once a call opens: the thought and the answer stay free (no mask),
// and from the `<|tool_call>` token on the call can only name a declared
// function and write arguments its compiled schema takes, through Gemma's
// own call grammar (`GemmaToolCallTokenConstraint`). The shared validator still
// checks every call before it leaves (`GemmaAutoCallCheck`).

import Foundation
import MLXLMCommon
import MLXLMServer

/// The process switch and admission of Gemma 4's `auto` tool grammar.
///
/// Without it a Gemma 4 `auto` call is sampled freely and checked after the
/// fact: before the response starts a call that breaks its declaration is
/// refused (`GemmaAutoCallCheck`), and after a streamed thought it leaves as
/// generated, where OpenRouter counts a schema miss against the endpoint.
/// Under the grammar the model can only write calls its compiled schemas take
/// (a declared name, declared and required parameters, value types, enums), in
/// one run, with no hold and nothing refused. The grammar cannot spell a
/// `format`, a `pattern` or numeric and length bounds: a request declaring any
/// of them does not compile and is served as before.
///
/// It applies to a Gemma 4 request that declares tools with `tool_choice`
/// `auto` on one Mac's engine that runs token constraints, on the pinned Gemma
/// prompt contract. A request it declines (a schema outside the compiled
/// subset, media, `logprobs`, a JSON `response_format`, client stop sequences,
/// a cluster pair or a native-tracked engine) is served exactly as before,
/// never refused. The thought and the answer are free spans, so a row drafts
/// there where the slot turns constraint spans on (`SDKFeatureDefaults`); a
/// call decodes under its mask.
///
/// The call's grammar is never closed early for the budget: a call the token
/// limit reaches is cut as generated and finishes `length`
/// (`TokenLimitCutPolicy`), never completed by the grammar.
///
/// On by default since 0.11.0 (TC): OpenRouter counts every schema miss of
/// an `auto` call against the endpoint, and a sampled call that breaks its
/// schema can no longer leave (`ToolCallSchemaGuard`), so the grammar is what
/// keeps such calls from being refused or dropped. Under the guard the
/// grammar holds the caller's declarations as received, with `nullable`
/// read as Draft 7 reads it, and a declaration outside the compiled subset
/// is held widened (`ForcedToolWiden`) instead of declined: what the
/// grammar cannot spell is left to the guard's check. `0`, `off`, `false` or
/// `no` turns it off (sampled calls are then checked only).
enum GemmaAutoToolGrammar {
    static let environmentKey = "DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR"
    static let defaultEnabled = true
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    static func isEnabled(_ value: String?) -> Bool {
        value == nil ? defaultEnabled : InklingAutoToolGrammar.isEnabled(value)
    }

    /// Whether the switch covers this model type.
    static func covers(modelType: String?, enabled: Bool = enabled) -> Bool {
        guard enabled, let modelType else { return false }
        return modelTypes.contains(modelType)
    }

    /// Cheap pre-check before the engine is asked whether it runs constraints:
    /// the switch, Gemma 4, and `auto` with declared tools.
    static func isCandidate(prepared: ToolChoicePromptPolicy.Prepared, modelType: String?,
                            enabled: Bool = enabled) -> Bool {
        covers(modelType: modelType, enabled: enabled) && prepared.mode == .auto
            && prepared.tools?.isEmpty == false
    }

    /// Compiled tools if this request falls within the `GemmaAutoToolGrammar`
    /// subset (shared between `constraint` and `ToolStreamPreparation` so a
    /// covered request streams tool-call deltas while generated instead of
    /// buffering until EOS).
    static func compiledToolsForRequest(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        context: ChatTemplateFixContext,
        logprobs: Bool = false,
        enabled: Bool = enabled
    ) -> [CompiledToolSchema]? {
        guard isCandidate(prepared: prepared, modelType: context.modelType, enabled: enabled),
              !logprobs, !MediaIngest.hasMedia(request),
              prepared.responseFormat == nil, request.responseFormat?.requiresJSONOutput != true,
              request.stop?.isEmpty ?? true,
              Gemma4TemplateFix.applies(to: context)
        else { return nil }
        // Under the guard: the declarations as received, compiled as written
        // or widened (`ToolCallSchemaGuard.grammarTools`).
        if ToolCallSchemaGuard.isEnabled {
            guard let held = ToolCallSchemaGuard.grammarTools(for: prepared, modelType: context.modelType),
                  !held.compiled.isEmpty else { return nil }
            return held.compiled
        }
        // Every declared tool in the compiled subset (the same compile the
        // same-Mac retry uses), else nil.
        guard let tools = InklingAutoCallRetry.forced(prepared)?.compiledTools, !tools.isEmpty else { return nil }
        return tools
    }

    /// Whether the auto-tool grammar covers this request's tool schemas so its
    /// calls are guaranteed valid in the sampler and may stream while generated.
    static func coversRequest(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        context: ChatTemplateFixContext,
        logprobs: Bool = false,
        enabled: Bool = enabled
    ) -> Bool {
        compiledToolsForRequest(
            prepared: prepared, request: request, context: context,
            logprobs: logprobs, enabled: enabled) != nil
    }

    /// The constraint for a candidate request, or nil (today's unconstrained
    /// calls). `runsTokenConstraints`: the slot's engine samples under one (not
    /// a cluster pair, not a native-tracked engine).
    static func constraint(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelType: String?,
        maxTokens: Int,
        stopTokenIDs: Set<Int>,
        logprobs: Bool,
        runsTokenConstraints: Bool,
        enabled: Bool = enabled, cacheScope: String? = nil
    ) -> GemmaAutoToolConstraint? {
        let context = ChatTemplateFixContext(modelId: request.model, modelType: modelType)
        guard runsTokenConstraints, maxTokens > 0, tokenizer.toolConstraintContractVerified,
              let tools = compiledToolsForRequest(
                  prepared: prepared, request: request, context: context,
                  logprobs: logprobs, enabled: enabled),
              let vocabulary = try? tokenizer.gemmaVocabulary(stopTokenIDs: stopTokenIDs),
              let opener = GemmaAutoToolConstraint.openerTokenID(in: vocabulary),
              // Its own masks key and chain through `pureAllowedTokenIDs`;
              // `ToolConstraintMasks`' preparation would only add work here.
              let call = try? ToolConstraintFactory.cachedGemmaAutoCallConstraint(
                  tools: tools, allowsParallel: prepared.allowsParallelCalls,
                  maxTokens: maxTokens, tokenizer: tokenizer, stopTokenIDs: stopTokenIDs,
                  vocabulary: vocabulary, cacheScope: cacheScope)
        else { return nil }
        return GemmaAutoToolConstraint(call: call, openerTokenID: opener,
                                       stopTokenIDs: vocabulary.stopTokenIDs,
                                       vocabularySize: vocabulary.pieces.count,
                                       maxTokens: maxTokens)
    }
}

/// Gemma 4 `auto`: free (unmasked) until the `<|tool_call>` token, then the
/// declared call grammar. State 0 is free; a call grammar state `s` is `s + 1`;
/// `released` is free again after a call the grammar could no longer follow.
final class GemmaAutoToolConstraint: CBv2FreeSpanTokenConstraint, @unchecked Sendable {
    static let free = 0
    /// After a call state with no allowed token (it cannot happen with an
    /// unbounded budget; defence in depth), every later token is free.
    static let released = Int.max

    let mode = CBv2TokenConstraintMode.auto
    let initialState = GemmaAutoToolConstraint.free
    let maxTokens: Int
    let fallbackTokenID: Int
    let openerTokenID: Int
    private let call: GemmaToolCallTokenConstraint
    private let stopTokenIDs: Set<Int>
    private let vocabularySize: Int

    init(call: GemmaToolCallTokenConstraint, openerTokenID: Int, stopTokenIDs: Set<Int>,
         vocabularySize: Int, maxTokens: Int? = nil) {
        self.call = call
        self.openerTokenID = openerTokenID
        self.stopTokenIDs = stopTokenIDs
        self.vocabularySize = vocabularySize
        self.maxTokens = maxTokens ?? call.maxTokens
        self.fallbackTokenID = call.fallbackTokenID
    }

    /// The `<|tool_call>` token, the only way a call opens.
    static func openerTokenID(in vocabulary: GemmaTokenVocabulary) -> Int? {
        let opener = Array("<|tool_call>".utf8)
        return vocabulary.pieces.firstIndex { $0 == opener }
    }

    /// Interns nothing: a call state's set comes from the call grammar's pure
    /// path (`GemmaToolCallTokenConstraint.pureAllowedTokenIDs`), with no
    /// budget, so it never closes a call early.
    func allowedTokenIDs(state: Int, remainingTokens: Int) -> [Int] {
        guard remainingTokens > 0 else { return [] }
        if state == Self.free || state == Self.released { return Array(0 ..< vocabularySize) }
        let allowed = guardedCallMask(state: state, remainingTokens: remainingTokens)
        return allowed.isEmpty ? Array(0 ..< vocabularySize) : allowed
    }

    /// With frame protection, an impossible call must not release an
    /// unrestricted vocabulary (including orphan markers) to the sampler.
    func guardedCallMask(state: Int, remainingTokens: Int) -> [Int] {
        guard remainingTokens > 0, state > 0, state != Self.released else { return [] }
        return call.pureAllowedTokenIDs(state: state - 1)
    }

    /// `allowedTokenIDs` has no observable effect beyond its result (it interns
    /// nothing), and `nextState` interns only host-confirmed tokens, so a row
    /// under this constraint never takes its batch off chained decode.
    var allowsChainedDecode: Bool { true }

    /// A call state's mask never depends on the budget (the grammar runs unbounded).
    func maskCacheKey(state: Int, remainingTokens: Int) -> Int? {
        guard remainingTokens > 0, state != Self.free, state != Self.released else { return nil }
        return state
    }

    func leavesUnmasked(state: Int) -> Bool { state == Self.free || state == Self.released }

    func isFreeSpan(state: Int) -> Bool { state == Self.free }

    /// Pure: interns nothing.
    func isFreeSpanContinuation(state: Int, tokenID: Int) -> Bool {
        state == Self.free && tokenID != openerTokenID && !stopTokenIDs.contains(tokenID)
    }

    func nextState(state: Int, tokenID: Int) -> Int? {
        if state == Self.free || state == Self.released {
            if stopTokenIDs.contains(tokenID) { return -1 }
            guard state == Self.free, tokenID == openerTokenID else { return state }
            return lift(call.nextState(state: call.initialState, tokenID: tokenID))
        }
        // A sampled token the call grammar refuses was drawn from a released
        // mask (`allowedTokenIDs`): the rest of the output is free.
        return lift(call.nextState(state: state - 1, tokenID: tokenID)) ?? Self.released
    }

    private func lift(_ state: Int?) -> Int? {
        guard let state else { return nil }
        return state == -1 ? -1 : state + 1
    }
}
