// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// Grammar-constrained JSON `response_format` answers to requests with images
/// or video. The text path constrains these answers (`GemmaJSONAnswerPolicy`,
/// `JSONAnswerPolicy`); before 0.10.21 a request with media skipped both and
/// was served prompt-only, so its answer could be prose, fenced or cut JSON, or
/// break its schema. The media path now asks the same policies with its
/// rendered media prompt (`MultiModelBatchSchedulerEngine`), under the same
/// rules: a request a policy declines keeps prompt-only steering, never a new
/// refusal. GLM-5.3-Flash's media path withholds and checks its own answers and
/// is not asked here.
enum MediaJSONAnswers {
    /// `DARKBLOOM_JSON_ANSWERS_MEDIA`: on by default; `0`, `off`, `false` or `no`
    /// (trimmed, any letter case) keeps media JSON answers prompt-only. The
    /// families' own switches (`DARKBLOOM_GEMMA_JSON_ANSWERS`,
    /// `DARKBLOOM_JSON_ANSWER_GRAMMAR`) still apply. Read once per process.
    static let environmentKey = "DARKBLOOM_JSON_ANSWERS_MEDIA"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    static func isEnabled(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty else { return true }
        return !["0", "off", "false", "no"].contains(value)
    }

    /// The constraint for a media request's JSON answer, or nil (prompt-only,
    /// as before). `request` carries the output budget the bridge resolved for
    /// the media prompt, and `promptTokens` is that rendered prompt. A cluster
    /// pair's media routes and an engine that runs no token constraint refuse
    /// one, so there the answer stays prompt-only.
    static func constraint(
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelID: String?,
        modelType: String?,
        defaultMaxTokens: Int,
        stopTokenIDs: Set<Int>,
        promptTokens: [Int],
        servesDistributedPair: Bool,
        acceptsTokenConstraints: Bool,
        enabled: Bool = enabled
    ) -> (any CBv2TokenConstraint)? {
        guard enabled, !servesDistributedPair, acceptsTokenConstraints,
              request.responseFormat?.requiresJSONOutput == true, modelType != "glm5_next" else { return nil }
        if let gemma = GemmaJSONAnswerPolicy.constraint(request: request, tokenizer: tokenizer, modelType: modelType,
            defaultMaxTokens: defaultMaxTokens, stopTokenIDs: stopTokenIDs, promptTokens: promptTokens,
            allowsMedia: true) {
            return gemma
        }
        return JSONAnswerPolicy.constraint(request: request, tokenizer: tokenizer, modelID: modelID,
            modelType: modelType, defaultMaxTokens: defaultMaxTokens, stopTokenIDs: stopTokenIDs,
            promptTokens: promptTokens, servesDistributedPair: servesDistributedPair,
            acceptsTokenConstraints: acceptsTokenConstraints, allowsMedia: true)
    }
}
