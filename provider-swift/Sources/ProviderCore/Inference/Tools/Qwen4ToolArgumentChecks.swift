// Copyright © 2026 Eigen Labs.

import Foundation

/// Qwen4-35B-A3B tool calls are checked as OpenRouter's tool-call validator
/// checks them: a string's `format` and a non-literal `pattern` are asserted.
///
/// This Mac asserts a `format` only with `DARKBLOOM_TOOL_ARGUMENT_FORMATS` on
/// (`ToolConstraintValidation.checksFormats`) and a non-literal `pattern` only
/// with `DARKBLOOM_TOOL_PATTERN_REGEX` on (`JSPatternRegex.enabled`), and both
/// are off by default. OpenRouter's validator asserts both, so a Qwen4 call that
/// passes this Mac's check could still count against the endpoint as a schema
/// mismatch. With this switch on, a Qwen4-35B-A3B request's tool-call checks
/// (`ToolConstraintValidation.validate`, `breaksDeclaration`) assert both,
/// whatever the two global switches say (`ToolChoicePromptPolicy.Prepared
/// .assertsArgumentFormats`). Every other model keeps the two global switches,
/// and response-format validation is unchanged.
///
/// A call that fails these checks is refused only where a call is already
/// checked: a `strict` function, a forced choice outside the compiled subset, a
/// call cut at the token limit, or an `auto` call checked before the response
/// starts. An `auto` call returned as generated leaves as before.
///
/// `DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any letter case), which keep Qwen4 on the two global switches, as
/// in 0.10.24. Read once per process; tests set `enabled`. A reviewed kill
/// switch (`Qwen4KillSwitches`): its restoring value keeps the serving profile.
enum Qwen4ToolArgumentChecks {
    static let environmentKey = "DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS"
    @TaskLocal static var enabled = InklingToolHeartbeatHold.isEnabled(
        ProcessInfo.processInfo.environment[environmentKey])
    private static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]

    /// Whether this model's tool-call checks assert `format` and a non-literal `pattern`.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        guard enabled, let modelType else { return false }
        return modelTypes.contains(modelType)
    }
}
