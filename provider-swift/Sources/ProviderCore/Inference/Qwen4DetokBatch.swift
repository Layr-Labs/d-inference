// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_QWEN4_DETOK_BATCH`: opt-in multi-token detokenization for the
/// Qwen4-35B-A3B targets (`qwen4_moe`, `qwen4_moe_text`) only. Unset or any
/// other value keeps the per-token `CBv2TextDetokenizer.push` loop. Every
/// other model family, including Flash-Next (`qwen4_exp`, `qwen4_exp_text`),
/// keeps the per-token loop even with the variable set.
enum Qwen4DetokBatch {
    static let environmentKey = "DARKBLOOM_QWEN4_DETOK_BATCH"

    private static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    private static let onWords: Set<String> = ["1", "true", "yes", "on"]

    static func enabled(
        modelType: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard
            let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            modelTypes.contains(type)
        else { return false }
        guard
            let raw = environment[environmentKey]?.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return onWords.contains(raw)
    }
}
