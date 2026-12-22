// Copyright © 2026 Eigen Labs.
import Foundation

/// Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`): a chat request whose output
/// limit is at most `bound` and that carries no thinking control renders the
/// no-thinking prompt (`MultiModelBatchSchedulerEngine.templateAdditionalContext`),
/// as a logprobs request does (`Qwen4LogprobsThinkingDefault`).
///
/// The model thinks by default, and a thought can spend a small limit before
/// any answer: the reply then ends inside its reasoning, `finish_reason`
/// `length`, with empty `content`. The limit is the request's `max_tokens`, or
/// the smaller `max_completion_tokens` (`MaxCompletionTokens`). Any explicit
/// control keeps its meaning (`enable_thinking` or its kwargs alias,
/// `reasoning_effort`, `reasoning.enabled`, `reasoning.effort`,
/// `reasoning.max_tokens`), so a caller that asks for reasoning still gets it.
/// A request without a limit is unchanged.
///
/// `DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF`: on by default. `0`, `false`,
/// `no` or `off` (trimmed, case-insensitive) keeps the model's default
/// thinking, as before. Read once per process. It is a reviewed switch
/// (`Qwen4KillSwitches`): the LaunchAgent forwards its off value, and that
/// value or `1` keeps a reviewed serving profile.
enum Qwen4SmallLimitThinkingDefault {
    static let environmentKey = "DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF"
    /// The same Qwen4-35B-A3B model types as `Qwen4LogprobsThinkingDefault`.
    static let modelTypes = Qwen4LogprobsThinkingDefault.modelTypes
    /// The output limit at or below which the no-thinking prompt applies.
    static let bound = 1_024

    static let enabledInProcess = enabled(in: ProcessInfo.processInfo.environment)

    /// Tests only (nil: the process's setting).
    @TaskLocal static var testEnabled: Bool?

    static var currentlyEnabled: Bool { testEnabled ?? enabledInProcess }

    static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    static func applies(modelType: String?, maxTokens: Int?, enabled: Bool = currentlyEnabled) -> Bool {
        guard enabled, let modelType, modelTypes.contains(modelType),
              let maxTokens, maxTokens > 0 else { return false }
        return maxTokens <= bound
    }
}
