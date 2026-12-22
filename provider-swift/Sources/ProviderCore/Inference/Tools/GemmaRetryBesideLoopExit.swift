// Copyright © 2026 Eigen Labs.

import Foundation

/// Lets a Gemma 4 `auto` request's same-Mac retry start beside its loop exit.
///
/// A same-Mac retry of a refused call (`GemmaAutoCallRetry`,
/// `GemmaFormatResample`, `GemmaChosenToolRetry`) is admitted only for a
/// request whose loop guard cannot end a repeating thought and continue the
/// answer (`LoopExitThinkingContinuation`). Both the guard and its exit are on
/// by default for Gemma 4, and the exit applies to every Gemma 4 request
/// without `logprobs`, so on default settings no Gemma 4 retry starts: a
/// refused call goes to another Mac.
///
/// With this switch on, a Gemma 4 request keeps its loop exit and its retry is
/// admitted too; the first attempt is served exactly as without the switch.
/// Which of the two serves the request is decided as it runs. Once the guard
/// has asked to end the thought (`GenerationLoopExitRecord.requested`), the
/// call comes from the exit's continuation, and a refusal of it is not retried
/// on this Mac: the coordinator sends the request to another Mac, as without
/// the switch. While it has not, a refused call is retried. A tool call
/// disarms the guard, so the exit cannot fire once a call has started.
///
/// A resample serves the request as sent, so it would carry an exit of its
/// own: it runs without one (a loop in it ends as `length`), so one response
/// never joins the exit's splice and the retry's.
///
/// `DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT`: off unless `1`, `on`, `true` or
/// `yes` (trimmed, any letter case). Read once per process; tests set `enabled`.
enum GemmaRetryBesideLoopExit {
    static let environmentKey = "DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT"
    @TaskLocal static var enabled = InklingAutoCallRetry.isEnabled(
        ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether this model's same-Mac retries may be admitted beside its loop exit.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        guard enabled, let modelType else { return false }
        return modelTypes.contains(modelType)
    }
}
