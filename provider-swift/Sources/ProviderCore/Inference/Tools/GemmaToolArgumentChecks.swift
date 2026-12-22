// Copyright © 2026 Eigen Labs.

import Foundation

/// Gemma 4 tool calls are checked as OpenRouter's tool-call validator checks
/// them: a string's `format` and a non-literal `pattern` are asserted, as for
/// Qwen4-35B-A3B (`Qwen4ToolArgumentChecks`).
///
/// This Mac asserts a `format` only with `DARKBLOOM_TOOL_ARGUMENT_FORMATS` on
/// (`ToolConstraintValidation.checksFormats`) and a non-literal `pattern` only
/// with `DARKBLOOM_TOOL_PATTERN_REGEX` on (`JSPatternRegex.enabled`), and both
/// are off by default. OpenRouter's validator asserts both, so a Gemma 4 call
/// that passed this Mac's check could still count against the endpoint as a
/// schema mismatch. With this switch on, a Gemma 4 request's tool-call checks
/// (`ToolConstraintValidation.validate`, `breaksDeclaration`) assert both,
/// whatever the two global switches say (`ToolChoicePromptPolicy.Prepared
/// .assertsArgumentFormats`). Every other model keeps its own rule, and
/// response-format validation is unchanged.
///
/// A call that fails these checks is refused only where a call is already
/// checked: a `strict` function, a forced choice outside the compiled subset, a
/// call cut at the token limit, or an `auto` call checked before the response
/// starts (`GemmaAutoCallCheck`). Gemma's tool grammar does not hold `format`
/// or `pattern`, so the same-Mac retry (`GemmaAutoCallRetry`) has no compiled
/// form for such a schema: the refusal ends the response and the coordinator
/// tries another Mac. An `auto` call returned as generated leaves as before.
///
/// `DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any letter case), which keep Gemma 4 on the two global switches,
/// as in 0.10.25. Read once per process; tests set `enabled`. The LaunchAgent
/// forwards it.
enum GemmaToolArgumentChecks {
    static let environmentKey = "DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS"
    @TaskLocal static var enabled = InklingToolHeartbeatHold.isEnabled(
        ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether this model's tool-call checks assert `format` and a non-literal `pattern`.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        guard enabled, let modelType else { return false }
        return modelTypes.contains(modelType)
    }
}
