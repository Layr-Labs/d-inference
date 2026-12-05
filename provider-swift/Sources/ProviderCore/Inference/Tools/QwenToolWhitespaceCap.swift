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
/// The setting is `Qwen4FamilyDefault`'s, so other families sample as before:
/// - unset: Qwen4-35B-A3B's held frames only (`qwen4_moe`, `qwen4_moe_text`);
///   the strict `auto` calls of Qwen 3.5/3.6 MoE and Qwen3.8-27B and Nemotron
///   3.5's held calls keep unbounded runs, as in build 21;
/// - `1`: every family whose frame the grammar holds;
/// - `0`, `off`, `false`, `no`, `none` or `disabled`: unbounded runs everywhere.
///
/// Read once per process; the LaunchAgent forwards it. Tests set `override`,
/// which decides for every family.
enum QwenToolWhitespaceCap {
    static let environmentKey = "DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP"

    typealias Setting = Qwen4FamilyDefault

    static let currentInProcess = setting(environment: ProcessInfo.processInfo.environment)

    static func setting(environment: [String: String]) -> Setting {
        .parse(environment[environmentKey])
    }

    /// Whether the cap is on for some family (it is, unless switched off).
    static func isEnabled(_ environment: [String: String]) -> Bool {
        setting(environment: environment) != .off
    }

    /// Tests only (nil: the process's setting): on or off for every family.
    @TaskLocal static var override: Bool?

    /// A constraint built without a model type (tests): the cap unless switched off.
    static var enabled: Bool { override ?? (currentInProcess != .off) }

    /// Whether a frame held for `modelType` caps its runs.
    static func covers(modelType: String?, setting: Setting = currentInProcess) -> Bool {
        override ?? setting.covers(modelType: modelType)
    }
}
