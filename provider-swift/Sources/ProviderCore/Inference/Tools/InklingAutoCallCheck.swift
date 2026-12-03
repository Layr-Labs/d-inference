// Copyright © 2026 Eigen Labs.

import Foundation

/// A completed Inkling 2 auto-call frame must satisfy the request's tool
/// declarations before its name or arguments leave. After visible reasoning,
/// answer text or an earlier call, a bad frame ends the stream with an error.
/// The retry wrapper only retries before commitment.
///
/// `DARKBLOOM_INKLING_AUTO_CALL_CHECK`: unset or any other value checks;
/// `0`, `off`, `false` or `no` (trimmed, any letter case) returns every `auto`
/// call as generated, as in 0.10.19. Read once per process.
enum InklingAutoCallCheck {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_CALL_CHECK"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// Whether this model's `auto` calls are checked throughout the response.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        enabled && Inkling2PromptContract.applies(modelType: modelType)
    }
}
