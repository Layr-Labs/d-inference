// Copyright © 2026 Eigen Labs.
import Foundation

/// Qwen4-35B-A3B (`qwen4_moe`, `qwen4_moe_text`): a chat request that asks for
/// OpenAI `logprobs` and carries no thinking control renders the no-thinking
/// prompt (`MultiModelBatchSchedulerEngine.templateAdditionalContext`).
///
/// OpenAI logprobs cover the answer's tokens (`logprobs.content`) and Qwen4
/// attaches entries to answer frames only (`ProviderLoop.logprobsCoverReasoning`
/// is false for it). Its default thinking can spend a small `max_tokens` before
/// any answer: at 64 tokens a reply ended in reasoning (`finish_reason`
/// `length`) with no entries. Any explicit control keeps its meaning, so a
/// caller that asks for reasoning still gets it.
///
/// `DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF=0` (or `false`, `no`, `off`;
/// trimmed, case-insensitive; read once per process; forwarded by the
/// LaunchAgent) keeps thinking on by default, as before.
enum Qwen4LogprobsThinkingDefault {
    static let environmentKey = "DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF"

    /// The same Qwen4-35B-A3B model types as `Qwen4NetworkPolicy.modelTypes`.
    static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]

    static let enabledInProcess = enabled(in: ProcessInfo.processInfo.environment)

    static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    static func applies(modelType: String?, enabled: Bool = enabledInProcess) -> Bool {
        guard enabled, let modelType else { return false }
        return modelTypes.contains(modelType)
    }
}
