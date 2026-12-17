// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_EXCEEDS_NODE_REASON` (OPEN #13, F-b): a single Mac's capacity
/// refusal of a request larger than the slot holds with nothing else running
/// (`OwnerMemoryRefusal.exceedsIdle`: the engine's could-never-fit refusal,
/// whose figures name the slot's whole admissible capacity, or the owner's
/// exceeds-idle words) reaches the coordinator as `request_exceeds_node`:
/// this Mac can never serve it, a bigger one may. Before, it read as
/// `request_exceeds_node_budget`, the live budget's "not right now". Both are
/// failure code `capacity` with rejection reason `kv_headroom`, and the
/// coordinator fails them over alike (`TransientCapacity`, then one
/// uptime-neutral 429); the reason is what its metrics and any later routing
/// can tell apart. A busy refusal, a pair's refusal and the shared KV
/// budget's no-headroom refusal keep `request_exceeds_node_budget`.
///
/// The coordinator path only (`ProviderLoop.sanitizedInferenceFailure`), and
/// Qwen4-35B-A3B only (`qwen4_moe`, `qwen4_moe_text`; `applies(toModelType:)`):
/// every other model keeps the reason it had before. The local API keeps its
/// 503 with the exceeds-idle words. Off (`0`, `false`, `no`, `off`):
/// `request_exceeds_node_budget`, as before. On by default; read once per
/// process; the LaunchAgent forwards it.
enum ExceedsNodeReason {
    static let environmentKey = "DARKBLOOM_EXCEEDS_NODE_REASON"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    /// The model types whose could-never-fit refusal reads `request_exceeds_node`:
    /// Qwen4-35B-A3B's (`EngineV2Factory.qwen4DecodeStepsDefaultModelTypes`).
    static let modelTypes = EngineV2Factory.qwen4DecodeStepsDefaultModelTypes

    static func applies(toModelType modelType: String?) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return modelTypes.contains(type)
    }
}
