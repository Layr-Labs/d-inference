// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR` (TESTAUDIT PE-1): a prompt whose exact
/// count fills one Mac's window (`promptExceedsContext`) reaches the
/// coordinator as a cluster pair reports the same bound
/// (`DistributedRequestRefusal.contextLengthExceeded`): failure code
/// `capacity`, error reason `request_exceeds_context`. The coordinator then
/// answers its uptime-neutral 429 `oversized_request` with Retry-After, as for
/// a pair, and OpenRouter can route to a longer-context provider. Before, the
/// frame was `invalid_request` / `client_error`, a generic 400.
///
/// The coordinator path only (`ProviderLoop.sanitizedInferenceFailure`): the
/// local API keeps its 400 `context_length_exceeded`
/// (`ProviderLoop.mapInferenceErrorToStatus` is unchanged). The advertised
/// context's own guard (`advertisedContextExceeded`), which on one Mac only a
/// negative output reaches, stays a client error. Off (`0`, `false`, `no`,
/// `off`): today's `invalid_request` / `client_error`. On by default; read
/// once per process; the LaunchAgent forwards it.
enum ContextRefusalAsPair {
    static let environmentKey = "DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }
}
