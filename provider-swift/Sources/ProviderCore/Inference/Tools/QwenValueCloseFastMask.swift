// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK`: how a held Qwen call frame
/// (`QwenStrictToolConstraint`) computes a text value's mask right after
/// its `</parameter>`, while the value-close rule (`QwenValueCloseGrammar`)
/// decides whether it closed the value (`QwenValueCloseWatch.isPending`).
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
/// The setting is `Qwen4FamilyDefault`'s: unset, Qwen4-35B-A3B's types only
/// (`qwen4_moe`, `qwen4_moe_text`); every other family keeps the full
/// simulation, unchanged. `1` every family whose call frame the grammar holds
/// (an operator opt-in; the masks are the same). `0`, `off`, `false`, `no`,
/// `none` or `disabled`: the full simulation everywhere. An operator who widens
/// `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` or `DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR` to
/// another family leaves its held calls on the full simulation unless this is
/// `1` too. Read once per process; the LaunchAgent forwards it; tests set
/// `override`.
enum QwenValueCloseFastMask {
    static let environmentKey = "DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK"
    /// The types it covers unset.
    static let defaultModelTypes: Set<String> = Qwen4FamilyDefault.modelTypes

    typealias Setting = Qwen4FamilyDefault

    static let currentInProcess = setting(environment: ProcessInfo.processInfo.environment)

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Setting?

    static var current: Setting { override ?? currentInProcess }

    static func setting(environment: [String: String]) -> Setting {
        .parse(environment[environmentKey])
    }

    /// Whether a frame held for `modelType` takes the fast mask.
    static func covers(modelType: String?, setting: Setting = current) -> Bool {
        setting.covers(modelType: modelType)
    }
}
