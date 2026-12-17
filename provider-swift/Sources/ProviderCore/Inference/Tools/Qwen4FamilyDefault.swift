// Copyright © 2026 Eigen Labs.

import Foundation

/// The setting of a provider switch whose behaviour is Qwen4-35B-A3B's by
/// default, so that every other family samples exactly as before (the
/// exactness rule: a shared change is model-type gated):
///
/// - unset, empty or any other value: `ToolArgumentGrammar.defaultModelTypes`
///   (`qwen4_moe`, `qwen4_moe_text`) only;
/// - `1`, `on`, `true` or `yes`: every family the code path serves (an
///   operator opt-in);
/// - `0`, `off`, `false`, `no`, `none` or `disabled`: off everywhere.
///
/// Trimmed, any case. Used by `QwenValueCloseFastMask`,
/// `QwenValueCloseGrammar` and `QwenToolWhitespaceCap`.
enum Qwen4FamilyDefault: Sendable, Equatable {
    /// Off everywhere.
    case off
    /// `modelTypes` only.
    case defaultTypes
    /// Every family.
    case everyFamily

    /// The types covered unset: Qwen4-35B-A3B's.
    static let modelTypes: Set<String> = ToolArgumentGrammar.defaultModelTypes

    private static let offWords: Set<String> = ["0", "off", "false", "no", "none", "disabled"]
    private static let onWords: Set<String> = ["1", "on", "true", "yes"]

    static func parse(_ raw: String?) -> Qwen4FamilyDefault {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if offWords.contains(value) { return .off }
        if onWords.contains(value) { return .everyFamily }
        return .defaultTypes
    }

    /// Whether a request for `modelType` takes the behaviour.
    func covers(modelType: String?) -> Bool {
        switch self {
        case .off: return false
        case .everyFamily: return true
        case .defaultTypes:
            guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                return false
            }
            return Self.modelTypes.contains(type)
        }
    }
}
