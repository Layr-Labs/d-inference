// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// One fresh draw on the same Mac, unconstrained, for a Gemma 4 `auto` request
/// whose call failed only its `format` or `pattern` checks before any of the
/// response left.
///
/// Gemma 4's checks (`GemmaToolArgumentChecks`) assert a string's `format` and
/// a non-literal `pattern` as the router's validator does. No grammar holds a
/// value to either, so such a refusal cannot use the same-Mac grammar retry
/// (`GemmaAutoCallRetry`): a list that declares one has no compiled form. With
/// this switch on, this Mac serves the request once more as it was sent: the
/// same rendered prompt (its prefix is cached), the same tools and tool choice,
/// and the caller's sampling settings unchanged, so the model draws again. The
/// new call is checked again before anything leaves, and its thought is held
/// again; a second refusal ends the response with that refusal, so the
/// coordinator fails over as before. A resample is never retried.
///
/// Nothing of the refused attempt leaves: the hold kept its thought and call
/// (`InklingToolReasoningHold`), and the splice starts the resample only while
/// nothing has been sent (`InklingAutoCallRetry.splice`). The response and its
/// usage are the resample's alone, as for the grammar retry: the refused
/// attempt's tokens are not billed. Its output is dropped from memory and never
/// logged; only the resample's count event is emitted (`tool_call_resample`),
/// and in this release it is dropped on the Mac: client telemetry is disabled
/// (`TelemetryClient.emit`), so nothing is counted or sent.
///
/// Skipped, straight to today's path, when a fresh draw would repeat the
/// refused one: a greedy request (temperature 0 or `top_k` 1 after the model's
/// defaults) or a request with a `seed`. A resample starts only within
/// `startBound` of the first attempt's start, so with the Gemma hold's 5-second
/// cap the whole exchange ends within `startBound` + 5 seconds; and only while
/// its held thought still has `minimumHoldWindow` before the hold would
/// release for the first-content deadline, which every attempt also checks.
/// Only a schema refusal its checks found for `format` or `pattern` alone is
/// resampled (`isSchemaRefusal`); each check decides afresh.
///
/// Only for a Gemma 4 `auto` request with declared tools, the auto-call check
/// and the argument checks on, no `logprobs`, no media, no JSON
/// `response_format`, on one Mac's engine, and only when its declared tools
/// have no compiled form (otherwise the grammar retry serves it).
///
/// `DARKBLOOM_GEMMA_FORMAT_RESAMPLE`: off unless `1`, `on`, `true` or `yes`
/// (trimmed, any letter case). Read once per process; tests set `enabled`.
enum GemmaFormatResample {
    static let environmentKey = "DARKBLOOM_GEMMA_FORMAT_RESAMPLE"
    @TaskLocal static var enabled = InklingAutoCallRetry.isEnabled(
        ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// A resample starts only this soon after the first attempt started.
    static let startBound: Duration = .seconds(4)

    /// Whether this model's format and pattern refusals may be resampled.
    static func applies(modelType: String?, enabled: Bool = enabled,
                        checked: Bool = GemmaAutoCallCheck.enabled) -> Bool {
        guard enabled, let modelType, modelTypes.contains(modelType) else { return false }
        return GemmaAutoCallCheck.applies(modelType: modelType, enabled: checked)
    }

    /// Whether a fresh draw under these settings could differ from the refused
    /// one: not greedy, no seed. `temperature` and `topK` are the request's
    /// values over the model's defaults, as the sampler reads them.
    static func drawsAfresh(temperature: Float, topK: Int, seeded: Bool) -> Bool {
        temperature > 0 && topK != 1 && !seeded
    }

    /// Whether a prepared first attempt may be resampled this way.
    static func admits(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, temperature: Float, topK: Int, seeded: Bool,
        enabled: Bool = enabled, checked: Bool = GemmaAutoCallCheck.enabled
    ) -> Bool {
        guard applies(modelType: modelType, enabled: enabled, checked: checked), !logprobs,
              prepared.mode == .auto, prepared.assertsArgumentFormats, prepared.validatesAutoCallsBeforeStart,
              prepared.tools?.isEmpty == false,
              !MediaIngest.hasMedia(request), prepared.responseFormat == nil,
              request.responseFormat?.requiresJSONOutput != true,
              drawsAfresh(temperature: temperature, topK: topK, seeded: seeded) else { return false }
        return InklingAutoCallRetry.forced(prepared) == nil
    }

    /// Whether a resample may still start, `elapsed` after the first attempt started.
    static func startsInTime(elapsed: Duration) -> Bool {
        elapsed <= startBound
    }

    /// The least time the resample's held thought needs before the hold's
    /// deadline release (`InklingToolReasoningHold.releaseAt`); with less, its
    /// thought would leave before its call is checked, so it does not start.
    static let minimumHoldWindow: Duration = .seconds(2)

    /// Whether the resample's hold still has `minimumHoldWindow` before it
    /// would release for the first-content deadline (`remaining`: the time
    /// to that release); a request without a deadline always has.
    static func holdsInTime(remaining: Duration?) -> Bool {
        remaining.map { $0 >= minimumHoldWindow } ?? true
    }

    /// Whether `error` is the refusal a resample serves: the call's arguments
    /// failed the declared schema (`ToolNoncomplianceCheck.schemaViolation`),
    /// not a frame that did not parse, an undeclared name or another check.
    static func isSchemaRefusal(_ error: Error) -> Bool {
        guard case .toolChoiceViolation(let reason)? = error as? MultiModelBatchSchedulerEngineError
        else { return false }
        return reason == ToolNoncomplianceCheck.schemaViolation
    }
}
