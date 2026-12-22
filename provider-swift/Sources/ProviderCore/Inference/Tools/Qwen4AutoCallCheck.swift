// Copyright © 2026 Eigen Labs.

import Foundation

/// Qwen4-35B-A3B `tool_choice` `auto` calls are checked like `strict` ones
/// until the response starts (`ToolChoicePromptPolicy.Prepared.validatesAutoCallsBeforeStart`),
/// as Gemma 4's (`GemmaAutoCallCheck`) and Inkling 2's (`InklingAutoCallCheck`) are.
///
/// The sampler already holds Qwen4's `auto` calls to their declaration
/// (`ToolArgumentGrammar`), but an assertion its grammar cannot spell
/// (`pattern`, `format`, `minimum`) and a request the grammar declines leave
/// the call as generated, where a router counts it against the endpoint.
/// While nothing of the response has left, such a call is refused instead, as
/// model noncompliance (422 `tool_noncompliance`), so `Qwen4AutoCallRetry` can
/// serve it once more on this Mac and, failing that, Darkbloom on another Mac.
/// Qwen4 is a native-channel family whose calls already leave whole when
/// generation ends (`ToolStreamPreparation.exposesCallsWhileGenerated`), so
/// the check moves no call byte. Once the response has started (reasoning or
/// an answer left), calls leave as generated, as before; a thinking request
/// starts with its reasoning unless the Qwen4 reasoning hold is on
/// (`InklingToolReasoningHold.appliesToQwen4`, off by default).
///
/// `DARKBLOOM_QWEN4_AUTO_CALL_CHECK`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any letter case), which return every Qwen4 `auto` call as
/// generated, as in 0.10.24. A reviewed Qwen4 kill switch (`Qwen4KillSwitches`):
/// an installed service's plist carries only its off word. Read once per process.
enum Qwen4AutoCallCheck {
    static let environmentKey = "DARKBLOOM_QWEN4_AUTO_CALL_CHECK"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    /// Qwen4-35B-A3B and its text config: the build whose served tool calls
    /// were measured (`ToolArgumentGrammar.defaultModelTypes`).
    static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]

    /// Whether `modelType` is one of `modelTypes` (trimmed, any letter case).
    static func covers(modelType: String?) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return modelTypes.contains(type)
    }

    /// Whether this model's `auto` calls are checked before the response starts.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        enabled && covers(modelType: modelType)
    }
}
