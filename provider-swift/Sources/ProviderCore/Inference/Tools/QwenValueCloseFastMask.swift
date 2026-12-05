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
/// The full simulation ran every piece of the vocabulary through all its
/// bytes, about four times per text value, on a state no earlier value
/// shared: ~160 ms per text value on Qwen4-35B-A3B (QUAL's F32).
///
/// Unset (or empty, or any other value): Qwen4-35B-A3B's types only
/// (`qwen4_moe`, `qwen4_moe_text`, as `ToolArgumentGrammar` holds them); every
/// other family (Qwen 3.5-3.8, Nemotron 3.5, Flash-Next) keeps the full
/// simulation, unchanged. `1`, `on`, `true` or `yes`: every family whose call
/// frame the grammar holds (an operator opt-in; the masks are the same).
/// `0`, `off`, `false` or `no`: the full simulation everywhere. Trimmed, any
/// case. Read once per process; the LaunchAgent forwards it; tests set
/// `override`.
enum QwenValueCloseFastMask {
    static let environmentKey = "DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK"
    /// The types it covers unset.
    static let defaultModelTypes: Set<String> = ToolArgumentGrammar.defaultModelTypes

    enum Setting: Sendable, Equatable {
        /// The full simulation everywhere.
        case off
        /// `defaultModelTypes` only.
        case defaultTypes
        /// Every family.
        case everyFamily
    }

    private static let offWords: Set<String> = ["0", "off", "false", "no"]
    private static let onWords: Set<String> = ["1", "on", "true", "yes"]

    static let currentInProcess = setting(environment: ProcessInfo.processInfo.environment)

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Setting?

    static var current: Setting { override ?? currentInProcess }

    static func setting(environment: [String: String]) -> Setting {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if offWords.contains(raw) { return .off }
        if onWords.contains(raw) { return .everyFamily }
        return .defaultTypes
    }

    /// Whether a frame held for `modelType` takes the fast mask.
    static func covers(modelType: String?, setting: Setting = current) -> Bool {
        switch setting {
        case .off: return false
        case .everyFamily: return true
        case .defaultTypes:
            guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return false
            }
            return defaultModelTypes.contains(type)
        }
    }
}
