// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// One more try on the same Mac, with the call held to its schema by Gemma 4's
/// tool grammar, for a Gemma 4 `auto` request whose call failed its check
/// before any of the response left.
///
/// `GemmaAutoCallCheck` refuses such a call (a missing `required` argument,
/// an undeclared one, a value of another type) as model noncompliance (422
/// `tool_noncompliance`), and the coordinator sends the request to another
/// Mac, which may run a version that returns the call unchecked. With this
/// switch on, this Mac serves it once more instead, through the same machinery
/// as Inkling 2's retry (`InklingAutoCallRetry`): the same rendered prompt
/// (its prefix is cached), as `tool_choice` `required` over the request's
/// declared tools (`InklingAutoCallRetry.forced`), so the sampler's Gemma tool
/// grammar (`GemmaToolCallTokenConstraint`) writes a declared function with
/// arguments its schema takes. The model already chose to call.
///
/// The response and its usage are the retry's alone, as for Inkling 2. A retry
/// that cannot start (the declared schemas have no compiled form, the failed
/// row still holds its slot, the first-content deadline passed) ends the
/// response with the first refusal, so the coordinator fails over as before; a
/// retry is never retried.
///
/// Only for a Gemma 4 `auto` request with declared tools and the auto-call
/// check on, no `logprobs`, no media, no JSON `response_format`, on one Mac's
/// engine. Never once anything of the response has left.
///
/// `DARKBLOOM_GEMMA_AUTO_CALL_RETRY`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any letter case), which turn it off. Read once per process.
enum GemmaAutoCallRetry {
    static let environmentKey = "DARKBLOOM_GEMMA_AUTO_CALL_RETRY"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether this model's refused `auto` calls may be retried this way.
    static func applies(modelType: String?, enabled: Bool = enabled,
                        checked: Bool = GemmaAutoCallCheck.enabled) -> Bool {
        guard enabled, let modelType, modelTypes.contains(modelType) else { return false }
        return GemmaAutoCallCheck.applies(modelType: modelType, enabled: checked)
    }

    /// Whether a prepared first attempt may be retried this way.
    static func admits(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, enabled: Bool = enabled, checked: Bool = GemmaAutoCallCheck.enabled
    ) -> Bool {
        guard applies(modelType: modelType, enabled: enabled, checked: checked), !logprobs,
              !MediaIngest.hasMedia(request), prepared.responseFormat == nil,
              request.responseFormat?.requiresJSONOutput != true else { return false }
        return InklingAutoCallRetry.forced(prepared) != nil
    }
}
