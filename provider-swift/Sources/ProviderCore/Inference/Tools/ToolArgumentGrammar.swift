// Copyright © 2026 Eigen Labs.
import Foundation

/// Every `auto` tool call held to its declaration in the sampler, `strict` or
/// not, on the builds this setting names (`QwenStrictToolGrammar` with
/// `lenient` schemas). Reasoning and text stay free; once a call frame opens,
/// its function name must be a declared tool, its parameter names declared
/// ones, its required parameters present, and each value one the parser reads
/// as an argument of the widened declaration (the assertions the grammar
/// cannot spell, such as `pattern` or `minimum`, are left to the model and to
/// validation; a parameter that does not compile is free text up to
/// `</parameter>`). A request the grammar declines is served as before.
/// Whether a request is held depends only on its schemas and the setting,
/// never on time.
///
/// Forced choices (`required`, named) are held the same way, with a call
/// required (`QwenStrictToolGrammar.forcedConstraint`).
///
/// `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR`: unset (or empty), Qwen4-35B-A3B only
/// (`defaultModelTypes`: `qwen4_moe` and its text config), the one model whose
/// served tool-call quality and cost were measured with it; every other type
/// is off, as before. An off word (`off`, `0`, `false`, `no`, `none`,
/// `disabled`): off for every type, Qwen4 included, as before this default.
/// An on word (`on`, `1`, `true`, `yes`): every supported type (native Qwen4,
/// Qwen 3.5–3.8, Nemotron 3.5 Lightning's listing builds). Any other value is
/// a comma-separated list of those `model_type`s. Read once per process; tests
/// set `override`.
enum ToolArgumentGrammar {
    static let environmentKey = "DARKBLOOM_TOOL_ARGUMENT_GRAMMAR"

    /// The native Qwen4 types, which write the Qwen 3.5 call frame.
    static let qwen4ModelTypes: Set<String> = ["qwen4_exp", "qwen4_exp_text", "qwen4_moe", "qwen4_moe_text"]
    /// The Qwen 3.5 template family (Qwen 3.5, 3.6, 3.8).
    static let qwen35ModelTypes: Set<String> = ["qwen3_5", "qwen3_5_moe"]
    /// Nemotron 3.5; only its listing builds (`QwenStrictToolGrammar.isEnabled`).
    static let nemotronModelType = "nemotron_h"
    /// The types this setting can name: every one writes the Qwen XML call frame.
    static let supportedModelTypes = qwen4ModelTypes.union(qwen35ModelTypes).union([nemotronModelType])
    /// Held when the setting is unset: Qwen4-35B-A3B (`qwen4_moe`, and
    /// `qwen4_moe_text` for its text config). Flash-Next (`qwen4_exp`) and
    /// every other type stay off unless named.
    static let defaultModelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]

    enum Setting: Sendable, Equatable {
        case off
        case models(Set<String>)
    }

    private static let offWords: Set<String> = ["off", "0", "false", "no", "none", "disabled"]
    private static let onWords: Set<String> = ["on", "1", "true", "yes"]

    static let currentInProcess = setting(environment: ProcessInfo.processInfo.environment)

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Setting?

    static var current: Setting { override ?? currentInProcess }

    static func setting(environment: [String: String]) -> Setting {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return .models(defaultModelTypes) }
        if offWords.contains(raw) { return .off }
        if onWords.contains(raw) { return .models(supportedModelTypes) }
        let entries = Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            .intersection(supportedModelTypes)
        return entries.isEmpty ? .off : .models(entries)
    }

    /// Whether `modelType`'s `auto` calls are held.
    static func covers(modelType: String?, setting: Setting = current) -> Bool {
        guard case .models(let types) = setting,
              let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return types.contains(type)
    }
}
