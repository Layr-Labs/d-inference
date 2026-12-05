// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK`: how a held Qwen call frame
/// (`QwenStrictToolConstraint`) computes a text value's mask right after
/// its `</parameter>`, while `DARKBLOOM_QWEN_VALUE_CLOSE` decides whether it
/// closed the value (`QwenValueCloseWatch.isPending`).
///
/// There, a piece can be refused only by a byte that ends something: `=` of
/// `<parameter=` (a key must still be open), `>` of `</function>` (the
/// required parameters must be given), or the last byte of a marker no value
/// may spell. Any other piece keeps the value text going or keeps the
/// pending whitespace, and is admitted as before. So only the pieces holding
/// one of those bytes are simulated; the rest are admitted without simulation,
/// as in an opaque span. The mask is the same set; only its cost changes.
/// Before, every piece of the vocabulary was simulated through all its bytes,
/// about twice per text value (after its `</parameter>` and after the line
/// break), on a state no earlier value shared: ~160 ms per text value on
/// Qwen4-35B-A3B (QUAL's F32).
///
/// On by default; `0`, `off`, `false` or `no` (trimmed, any case) restores the
/// full simulation. Read once per process; the LaunchAgent forwards it; tests
/// set `override`.
enum QwenValueCloseFastMask {
    static let environmentKey = "DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }
}
