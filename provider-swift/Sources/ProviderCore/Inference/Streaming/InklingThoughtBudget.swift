// Copyright © 2026 Eigen Labs.

import Foundation

/// Inkling 2 Mini's thought budget: the most tokens a row may spend inside its
/// thought message before the provider ends the thought and the model writes
/// its answer.
///
/// Off unless this Mac sets `DARKBLOOM_INKLING_THOUGHT_BUDGET` to a positive
/// number of tokens. Unset, `0`, `off` or anything that is not a positive
/// number keeps today's behaviour exactly: no budget, whatever the request
/// asks. With the key set, a request's own `reasoning.max_tokens` may only
/// lower the budget, never raise it.
///
/// The count is per delta, from the delta that opens the thought: a row stops
/// at B tokens or later, by at most one delta (with drafting, one accepted
/// round's tokens).
///
/// The budget ends a thought the way the loop guard's exit does
/// (`GenerationLoopExitThinking`, `inklingThought`): the row stops, and the
/// request continues from its own tokens with `<|end_message|>` and an open
/// answer message appended (`LoopExitThinkingContinuation`), the answer
/// capped at `GenerationLoopExitThinkingPolicy.answerTokenLimit`. It never
/// uses the engine's per-request reasoning budget, which keeps a whole request
/// target-only (no drafting). Like the exit, it is off for requests that ask
/// for logprobs (the forced tokens have none) and for a pair's requests, and
/// for constrained, forced-tool and JSON outputs (`GenerationLoopGuardPolicy`).
/// It applies on one Mac's text path (`MultiModelBatchSchedulerEngine`); image
/// and video requests keep today's behaviour.
enum InklingThoughtBudget {
    static let environmentKey = "DARKBLOOM_INKLING_THOUGHT_BUDGET"

    /// This Mac's budget, read once per process. A test binds its own for the
    /// requests its task serves (`$current.withValue`); nothing else does, so
    /// every request reads the process's value.
    @TaskLocal static var current: Int? = macBudget(environment: ProcessInfo.processInfo.environment)

    /// The Mac's budget in tokens, or nil for no budget: unset, empty, `0`,
    /// an off word, or anything that is not a positive whole number.
    static func macBudget(environment: [String: String]) -> Int? {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// The line this Mac logs at startup for the key, or nil when the key is
    /// unset, so a Mac without it logs nothing new: the budget it sets, or that
    /// a value that is not a positive whole number is ignored.
    static func startupLine(environment: [String: String]) -> String? {
        guard environment[environmentKey] != nil else { return nil }
        guard let value = macBudget(environment: environment) else { return "\(environmentKey): invalid, ignored" }
        return "\(environmentKey)=\(value)"
    }

    /// The budget for one request, or nil when it gets none: not Inkling 2,
    /// no budget on this Mac, a logprobs request, or a pair's request.
    /// `requested` is the request's own `reasoning.max_tokens`
    /// (`ChatTemplateControls.reasoningBudgetTokens`).
    static func resolve(
        modelType: String?, requested: Int?, logprobs: Bool, servesPair: Bool,
        macBudget: Int? = current
    ) -> Int? {
        guard let macBudget, Inkling2PromptContract.applies(modelType: modelType), !logprobs, !servesPair else {
            return nil
        }
        guard let requested, requested > 0 else { return macBudget }
        return min(macBudget, requested)
    }
}
