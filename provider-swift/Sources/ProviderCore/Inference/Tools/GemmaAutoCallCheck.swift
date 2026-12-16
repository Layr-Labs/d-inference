// Copyright © 2026 Eigen Labs.

import Foundation

/// Gemma 4 `tool_choice` `auto` calls are checked like `strict` ones until the
/// response starts (`ToolChoicePromptPolicy.Prepared.validatesAutoCallsBeforeStart`),
/// as Inkling 2's are (`InklingAutoCallCheck`).
///
/// Gemma 4's parser returns a call that keeps its frame grammar but breaks the
/// caller's schema (a missing `required` argument, an undeclared one, a value
/// of another type) as a call (`GrammarOnlyToolParsing`), and an `auto` call
/// without `strict` leaves as generated, so OpenRouter counts it against the
/// endpoint (SchemaMismatch). When `GemmaAutoToolGrammar` covers the request
/// (the default for `gemma4`/`gemma4_text` with compilable tool schemas), the
/// sampler holds each call to its declared name and compiled schema once
/// `<|tool_call>` opens, so `ToolStreamPreparation` streams deltas while they
/// are written without buffering until EOS. Requests declined by the auto-tool
/// grammar (or when `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR=0`) keep complete-call
/// withholding so a breaking call can still be refused before anything leaves,
/// as model noncompliance (422 `tool_noncompliance`), and retried. Once the
/// response has started (an answer or reasoning left), calls leave as generated.
///
/// `DARKBLOOM_GEMMA_AUTO_CALL_CHECK`: unset or any other value checks; `0`,
/// `off`, `false` or `no` (trimmed, any letter case) streams every `auto` call
/// and returns it as generated, as in 0.10.19. Read once per process.
enum GemmaAutoCallCheck {
    static let frameAtLimitKey = "DARKBLOOM_GEMMA_AUTO_TOOL_FRAME_AT_LIMIT"
    static let frameAtLimitEnabled = InklingAutoCallRetry.isEnabled(ProcessInfo.processInfo.environment[frameAtLimitKey])
    static let environmentKey = "DARKBLOOM_GEMMA_AUTO_CALL_CHECK"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether this model's `auto` calls are checked before the response starts.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        guard enabled, let modelType else { return false }
        return modelTypes.contains(modelType)
    }
}
