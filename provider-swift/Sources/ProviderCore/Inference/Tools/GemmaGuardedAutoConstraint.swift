// Copyright © 2026 Eigen Labs.

import MLXLMCommon
import MLXLMServer

extension MultiModelBatchSchedulerEngine {
    /// Resolve both Gemma auto policies at the same scheduler decision. Keep
    /// the previous selection on schema-guard rollback and on grammar decline.
    static func gemmaAutoConstraint(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle, modelType: String?, maxTokens: Int, stopTokenIDs: Set<Int>,
        logprobs: Bool, servesDistributedPair: Bool, tracksNativeShutdown: Bool,
        logitsWidth: Int?, cacheScope: String?,
        orphanMode: GemmaOrphanCallGuard.Mode = GemmaOrphanCallGuard.mode,
        grammarEnabled: Bool = GemmaAutoToolGrammar.enabled
    ) -> (any CBv2TokenConstraint)? {
        let runs = !servesDistributedPair && !tracksNativeShutdown
        let orphan = GemmaOrphanCallGuard.constraint(
            prepared: prepared, request: request, tokenizer: tokenizer, modelType: modelType,
            maxTokens: maxTokens, stopTokenIDs: stopTokenIDs, runsTokenConstraints: runs,
            logitsWidth: logitsWidth, mode: orphanMode)
        if let orphan, !ToolCallSchemaGuard.isEnabled { return orphan }
        guard let grammar = GemmaAutoToolGrammar.constraint(
            prepared: prepared, request: request, tokenizer: tokenizer, modelType: modelType,
            maxTokens: maxTokens, stopTokenIDs: stopTokenIDs, logprobs: logprobs,
            runsTokenConstraints: runs, enabled: grammarEnabled, cacheScope: cacheScope)
        else { return orphan }
        guard let orphan else { return grammar }
        return GemmaGuardedAutoConstraint(grammar: grammar, orphan: orphan)
    }
}

/// Before the opener the orphan guard owns the mask. After it the byte
/// grammar owns every boundary, including parallel calls whose delimiters
/// span several tokens. It admits stops only after a complete call.
final class GemmaGuardedAutoConstraint: CBv2FreeSpanTokenConstraint, Sendable {
    private let grammar: GemmaAutoToolConstraint
    private let orphan: GemmaOrphanCallGuardConstraint
    let initialState: Int
    let maxTokens: Int
    let mode = CBv2TokenConstraintMode.auto
    var fallbackTokenID: Int { grammar.fallbackTokenID }
    var allowsChainedDecode: Bool { true }

    init(grammar: GemmaAutoToolConstraint, orphan: GemmaOrphanCallGuardConstraint) {
        self.grammar = grammar
        self.orphan = orphan
        initialState = grammar.initialState
        maxTokens = grammar.maxTokens
    }

    func allowedTokenIDs(state: Int, remainingTokens: Int) -> [Int] {
        if state == GemmaAutoToolConstraint.free {
            return orphan.allowedTokenIDs(state: orphan.initialState, remainingTokens: remainingTokens)
        }
        return grammar.guardedCallMask(state: state, remainingTokens: remainingTokens)
    }

    func maskCacheKey(state: Int, remainingTokens: Int) -> Int? {
        remainingTokens > 0 ? state : nil
    }

    func isFreeSpan(state: Int) -> Bool { state == GemmaAutoToolConstraint.free }

    func isFreeSpanContinuation(state: Int, tokenID: Int) -> Bool {
        isFreeSpan(state: state) && orphan.isFreeSpanContinuation(state: orphan.initialState, tokenID: tokenID)
    }

    func nextState(state: Int, tokenID: Int) -> Int? {
        if state == GemmaAutoToolConstraint.free && tokenID != grammar.openerTokenID {
            return orphan.nextState(state: orphan.initialState, tokenID: tokenID)
        }
        guard let next = grammar.nextState(state: state, tokenID: tokenID),
              next != GemmaAutoToolConstraint.released else { return nil }
        return next
    }

    private init(resuming source: GemmaGuardedAutoConstraint, state: Int, budget: Int) {
        grammar = source.grammar
        orphan = source.orphan
        initialState = state
        maxTokens = budget
    }

    func continuing(after output: [Int], maxTokens: Int) throws -> GemmaGuardedAutoConstraint {
        var state = initialState
        for token in output {
            guard let next = nextState(state: state, tokenID: token), next >= 0 else {
                throw ToolConstraintSchemaError.invalid("invalid Gemma tool continuation")
            }
            state = next
        }
        return GemmaGuardedAutoConstraint(resuming: self, state: state, budget: maxTokens)
    }
}
