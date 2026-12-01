// Copyright © 2026 Eigen Labs.

import Foundation

/// Inkling 2 `tool_choice` `auto` calls are checked like `strict` ones until
/// the response starts (`ToolChoicePromptPolicy.Prepared.validatesAutoCallsBeforeStart`).
///
/// An `auto` call without `strict` leaves as generated, as OpenAI and vLLM
/// return it: a call to an undeclared function, or with arguments its schema
/// refuses, reaches the client, and OpenRouter counts it against the endpoint
/// (UnknownName, SchemaMismatch). While nothing of the response has left, such
/// a call is refused instead, as model noncompliance (422
/// `tool_noncompliance`), so Darkbloom can retry the request on another Mac.
/// Once the response has started (an answer, reasoning, or an earlier call
/// left), calls leave as generated, as before, so a started response never
/// breaks for this check. The heartbeat of a withheld thought does not start
/// it while `InklingToolHeartbeatHold` holds that heartbeat.
///
/// `DARKBLOOM_INKLING_AUTO_CALL_CHECK`: unset or any other value checks;
/// `0`, `off`, `false` or `no` (trimmed, any letter case) returns every `auto`
/// call as generated, as in 0.10.19. Read once per process.
enum InklingAutoCallCheck {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_CALL_CHECK"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// Whether this model's `auto` calls are checked before the response starts.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        enabled && Inkling2PromptContract.applies(modelType: modelType)
    }
}
