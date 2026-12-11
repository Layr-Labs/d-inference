// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// One more try on the same Mac, its call held to the schema of the function
/// the model chose, for a Gemma 4 `auto` request whose one call broke that
/// function's schema before any of the response left, when the request's
/// declared tools as a whole have no compiled form.
///
/// The grammar retry (`GemmaAutoCallRetry`) compiles every declared tool, so a
/// single tool the grammar cannot hold (a union of a string and an object, a
/// `format`) turns it off for the whole request. The model already chose its
/// function, though: with this switch on, a refused call to a declared
/// function F is served once more on this Mac as a call to F alone. The
/// prompt renders exactly as before (the same messages and declared tools, no
/// added instruction, its prefix cached); only the sampler's grammar is built
/// from F's schema, so the call can name only F and write only arguments F's
/// schema takes. Where the grammar cannot hold F's schema as written, it holds
/// F's widened schema (`ForcedToolWiden`: the same names, types, required keys
/// and closed objects, without what it cannot spell), and that call leaves
/// whole and is checked against F's schema as sent before anything has left
/// (`ToolChoicePromptPolicy.Prepared.checksForcedCallsBeforeStart`). The whole
/// response is generated again; nothing of the refused attempt leaves, and the
/// response and its usage are the retry's alone, as for the grammar retry.
/// The call is checked again before it leaves; a second refusal ends the
/// response with that refusal, so the coordinator fails over as before, and a
/// retry is never retried. The retry calls F although the request asked for
/// `auto`: the model had already chosen to call it.
///
/// Not for a refusal for `format` or `pattern` alone (`GemmaFormatResample`
/// serves those; a grammar cannot hold them), more than one call, an
/// undeclared function, or an F whose schema neither form holds.
/// It starts within the resample's bounds (`GemmaFormatResample.startBound`,
/// `minimumHoldWindow`). Only for a Gemma 4 `auto` request with declared tools
/// and the auto-call check on, no `logprobs`, no media, no JSON
/// `response_format`, on one Mac's engine.
///
/// `DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY`: off unless `1`, `on`, `true` or `yes`
/// (trimmed, any letter case). Read once per process; tests set `enabled`.
enum GemmaChosenToolRetry {
    static let environmentKey = "DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY"
    @TaskLocal static var enabled = InklingAutoCallRetry.isEnabled(
        ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether this model's refused calls may be retried this way.
    static func applies(modelType: String?, enabled: Bool = enabled,
                        checked: Bool = GemmaAutoCallCheck.enabled) -> Bool {
        guard enabled, let modelType, modelTypes.contains(modelType) else { return false }
        return GemmaAutoCallCheck.applies(modelType: modelType, enabled: checked)
    }

    /// Whether a prepared first attempt may be retried this way: its declared
    /// tools as a whole have no compiled form (otherwise the grammar retry
    /// serves it).
    static func admits(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, enabled: Bool = enabled, checked: Bool = GemmaAutoCallCheck.enabled
    ) -> Bool {
        guard applies(modelType: modelType, enabled: enabled, checked: checked), !logprobs,
              prepared.mode == .auto, prepared.validatesAutoCallsBeforeStart, prepared.tools?.isEmpty == false,
              !MediaIngest.hasMedia(request), prepared.responseFormat == nil,
              request.responseFormat?.requiresJSONOutput != true else { return false }
        return InklingAutoCallRetry.forced(prepared) == nil
    }
}
