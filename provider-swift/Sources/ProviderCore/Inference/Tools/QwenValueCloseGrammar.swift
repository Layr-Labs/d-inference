// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// `DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR`: F31's grammar half, the sampling side
/// of the value-close rule (`QwenXMLValueClose`: a value ends at the first
/// `</parameter>` followed by optional whitespace and `<parameter=` or
/// `</function>`), and which families it changes.
///
/// It decides how two token constraints read a text value's end:
/// - a held Qwen call frame (`QwenStrictToolConstraint`, `QwenValueCloseWatch`);
/// - the Qwen 3.5 call end guard (`QwenCallEndGuard`, `QwenCallEndBoundary`).
/// Off, a text value closes at its first `</parameter>`, as in build 21.
/// A third reader is not under this key: Qwen4-35B-A3B's forced fallback
/// (`Qwen4NativeToolConstraint`, when the argument grammar declines a forced
/// call) tracks a frame's end with the SDK's `Qwen35ToolFrameScanner()`,
/// whose default follows `DARKBLOOM_QWEN_VALUE_CLOSE` alone. So `0` here
/// leaves that tracking on the rule for A3B; `DARKBLOOM_QWEN_VALUE_CLOSE=0`
/// reverts it.
///
/// The setting is `Qwen4FamilyDefault`'s:
/// - unset: Qwen4-35B-A3B's types only (`qwen4_moe`, `qwen4_moe_text`). Every
///   other family's tokens stay as they were: strict `auto` calls on Qwen
///   3.5/3.6 MoE and Qwen3.8-27B, Nemotron 3.5's held calls, and the call end
///   guard on Qwen 3.5-family forced calls;
/// - `1`: every family;
/// - `0`, `off`, `false`, `no`, `none` or `disabled`: off everywhere.
///
/// `DARKBLOOM_QWEN_VALUE_CLOSE=0` (the SDK's parser switch, read once per
/// process) turns it off as well, so a value the grammar lets a model write
/// is always one the parser can read. The parser half itself stays global:
/// it changes no token, only how a frame's text is read. On another family
/// a HELD frame (the grammar) therefore closes a value at its first
/// `</parameter>`, and the parser reads the same frame by the rule, which
/// closes it at that same tag: after a `</parameter>` the old grammar admits
/// only the framing. The Qwen 3.5 guard holds no argument bytes, so there the
/// model may write more value text after a `</parameter>`: the guard then
/// tracks the value by the old rule (closed at that tag) while the parser
/// reads it by the new one (still open), and the two can disagree on where
/// the frame ends.
///
/// Read once per process; the LaunchAgent forwards it; tests set `override`.
enum QwenValueCloseGrammar {
    static let environmentKey = "DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR"

    typealias Setting = Qwen4FamilyDefault

    static let currentInProcess = Setting.parse(ProcessInfo.processInfo.environment[environmentKey])

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Setting?

    static var current: Setting { override ?? currentInProcess }

    static func setting(environment: [String: String]) -> Setting {
        .parse(environment[environmentKey])
    }

    /// Whether a constraint built for `modelType` reads values by the rule:
    /// the SDK's switch is on and this one covers the type.
    static func covers(modelType: String?, setting: Setting = current,
                       valueClose: Bool = QwenXMLValueClose.isEnabled) -> Bool {
        valueClose && setting.covers(modelType: modelType)
    }
}
