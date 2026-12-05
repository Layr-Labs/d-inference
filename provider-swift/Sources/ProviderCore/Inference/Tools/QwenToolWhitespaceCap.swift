// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP`: a held Qwen call frame
/// (`QwenStrictToolConstraint`: the strict-call grammar and the argument
/// grammar, `auto` and forced) caps each run of whitespace the call parser
/// skips at 64 bytes, as a capped JSON answer does (`JSONAnswerPolicy`).
///
/// The runs are:
/// - between the JSON tokens of a typed value, and after a complete value,
///   before the line break that closes it;
/// - in a forced answer, before `<tool_call>`, and between `<tool_call>` and
///   `<function=`.
///
/// Whitespace there never changes the arguments, so no call is refused. A
/// model reaching for a byte the declaration refuses can no longer fill its
/// budget with blanks instead of closing the frame. QUAL's fuzz request
/// fz-038 is that shape: unheld, the model wrote "100.5\t200.75" for a
/// `number` its description calls tab-separated. Held, the tab after `100.5`
/// is admitted and the `2` refused, and the forced call ran to `max_tokens`
/// with no call. Text values and JSON strings are content, never capped.
///
/// On by default; `0`, `off`, `false` or `no` (trimmed, any case) restores
/// unbounded runs. Read once per process; the LaunchAgent forwards it; tests
/// set `override`.
enum QwenToolWhitespaceCap {
    static let environmentKey = "DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }
}
