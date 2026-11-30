// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// Inkling 2's engine output cap: the most tokens an Inkling 2 row's engine
/// request may ask for.
///
/// Off unless this Mac sets `DARKBLOOM_INKLING_MAX_TOKENS_CAP` to a positive
/// number of tokens, C. Unset, `0`, `off` or anything that is not a positive
/// number keeps today's behaviour exactly: the engine request asks for what
/// the client asked. With the key set, an Inkling 2 request's `max_tokens` is
/// lowered to C when it asks for more or names none, so the engine reserves
/// KV for its prompt plus C tokens instead of plus `max_tokens`.
///
/// This is a contract change for such a request: a row that would run past C
/// ends there, finish reason `length`. Pair it with the thought budget
/// (`InklingThoughtBudget`, B) as C >= B + 8,192 (the continuation's answer
/// cap, `GenerationLoopExitThinkingPolicy.answerTokenLimit`) + a margin, so a
/// row the budget stopped is never cut by the cap. A request that applied it
/// records C on its profile (`max_tokens_cap`). Like the thought budget, it
/// never applies to a pair's request (`servesDistributedPair`), so the two
/// Macs of a pair never disagree about a row's limit.
enum InklingMaxTokensCap {
    static let environmentKey = "DARKBLOOM_INKLING_MAX_TOKENS_CAP"

    /// This Mac's cap, read once per process.
    static let current = macCap(environment: ProcessInfo.processInfo.environment)

    /// The Mac's cap in tokens, or nil for none: unset, empty, `0`, an off
    /// word, or anything that is not a positive whole number.
    static func macCap(environment: [String: String]) -> Int? {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// The line this Mac logs at startup for the key, or nil when the key is
    /// unset, so a Mac without it logs nothing new: the cap it sets, or that a
    /// value that is not a positive whole number is ignored.
    static func startupLine(environment: [String: String]) -> String? {
        guard environment[environmentKey] != nil else { return nil }
        guard let value = macCap(environment: environment) else { return "\(environmentKey): invalid, ignored" }
        return "\(environmentKey)=\(value)"
    }

    /// The engine request's lowered `max_tokens`, or nil to leave it as it
    /// is: not Inkling 2, a pair's request, no cap on this Mac, or a request
    /// that already asks for at most the cap.
    static func clamped(modelType: String?, requested: Int?, servesPair: Bool, cap: Int? = current) -> Int? {
        guard let cap, Inkling2PromptContract.applies(modelType: modelType), !servesPair else { return nil }
        if let requested, requested <= cap { return nil }
        return cap
    }

    /// Lowers `request.maxTokens` to the cap where `clamped` says so, and
    /// returns the cap it applied (nil: the request is untouched).
    @discardableResult
    static func apply(
        to request: inout OpenAIChatCompletionRequest, modelType: String?, servesPair: Bool, cap: Int? = current
    ) -> Int? {
        guard let capped = clamped(
            modelType: modelType, requested: request.maxTokens, servesPair: servesPair, cap: cap)
        else {
            return nil
        }
        request.maxTokens = capped
        return capped
    }
}
