// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// `DARKBLOOM_QWEN4_DETOK_BATCH`: opt-in multi-token detokenization for Qwen4
/// targets (`qwen4_moe`, `qwen4_moe_text`, and every other Qwen4 target whose
/// layer kinds carry a QSA indexer). Unset or any other value keeps the
/// per-token `CBv2TextDetokenizer.push` loop. Other model families never take
/// it, even with the variable set.
enum Qwen4DetokBatch {
    static let environmentKey = "DARKBLOOM_QWEN4_DETOK_BATCH"

    private static let onWords: Set<String> = ["1", "true", "yes", "on"]

    static func enabled(
        layerKinds: [CBv2LayerKind],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard layerKinds.contains(where: { $0.qwen4IndexerCompressRatio != nil }) else {
            return false
        }
        guard
            let raw = environment[environmentKey]?.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return onWords.contains(raw)
    }
}
