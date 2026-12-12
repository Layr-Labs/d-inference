// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_TOOL_CONSTRAINT_MASKS`: off by default. An on word (`1`, `true`,
/// `yes`, `on`; trimmed, any case) lets the forced and no-tool call grammars
/// (`GemmaToolCallTokenConstraint`, `GemmaNoToolTokenConstraint`,
/// `Qwen4NativeToolConstraint`) key the sampler's per-request mask cache
/// (`maskCacheKey`) and keep their batch on chained decode
/// (`allowsChainedDecode`). The allowed sets are unchanged: equal keys give
/// equal sets, and a lookup creates no grammar state. No cache is added here:
/// the masks live in the SDK's per-row cache, bounded and freed with the
/// request. Read once per process; each constraint reads it when built.
enum ToolConstraintMasks {
    static let environmentKey = "DARKBLOOM_TOOL_CONSTRAINT_MASKS"
    static let isEnabled = enabled(ProcessInfo.processInfo.environment[environmentKey])

    static func enabled(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return ["1", "true", "yes", "on"].contains(value)
    }
}
