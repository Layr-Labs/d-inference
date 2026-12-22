// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// One more try on the same Mac, with the call framed by Qwen4's forced-call
/// constraint, for a Qwen4-35B-A3B `auto` request whose call failed its check
/// before any of the response left.
///
/// `Qwen4AutoCallCheck` refuses such a call as model noncompliance (422
/// `tool_noncompliance`), and the coordinator sends the request to another
/// Mac. With this switch on, this Mac serves it once more first, through the
/// same machinery as Inkling 2's and Gemma 4's retries (`InklingAutoCallRetry`):
/// the same rendered prompt (its prefix is cached), as `tool_choice`
/// `required` over the request's declared tools (`InklingAutoCallRetry.forced`),
/// so the sampler frames the call (`ToolConstraintFactory`:
/// `QwenStrictToolGrammar.forcedConstraint`, else `Qwen4NativeToolConstraint`).
/// The model already chose to call. That grammar cannot spell `pattern`,
/// `format` or `minimum` either, so a retry of such a call can fail again.
///
/// The response and its usage are the retry's alone, as for Inkling 2: the
/// failed attempt's tokens are not billed. A retry that cannot start (the
/// declared schemas have no compiled form, the failed row still holds its
/// slot, the first-content deadline passed) ends the response with the first
/// refusal, so the coordinator fails over as before; a retry that fails is
/// refused as any request is, and is never retried on this Mac.
///
/// Only for a Qwen4 `auto` request with declared tools and the auto-call check
/// on, no `logprobs`, no media, no JSON `response_format`, on one Mac's
/// engine. Never once anything of the response has left.
///
/// `DARKBLOOM_QWEN4_AUTO_CALL_RETRY`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any letter case), which turn it off. A reviewed Qwen4 kill switch
/// (`Qwen4KillSwitches`). Read once per process.
enum Qwen4AutoCallRetry {
    static let environmentKey = "DARKBLOOM_QWEN4_AUTO_CALL_RETRY"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// Whether this model's refused `auto` calls may be retried this way.
    static func applies(modelType: String?, enabled: Bool = enabled,
                        checked: Bool = Qwen4AutoCallCheck.enabled) -> Bool {
        enabled && Qwen4AutoCallCheck.applies(modelType: modelType, enabled: checked)
    }

    /// Whether a prepared first attempt may be retried this way.
    static func admits(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, enabled: Bool = enabled, checked: Bool = Qwen4AutoCallCheck.enabled
    ) -> Bool {
        guard applies(modelType: modelType, enabled: enabled, checked: checked), !logprobs,
              !MediaIngest.hasMedia(request), prepared.responseFormat == nil,
              request.responseFormat?.requiresJSONOutput != true else { return false }
        return InklingAutoCallRetry.forced(prepared) != nil
    }
}
