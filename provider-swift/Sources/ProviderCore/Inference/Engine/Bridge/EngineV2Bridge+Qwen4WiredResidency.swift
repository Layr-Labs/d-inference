// Standing wired residency for a Qwen4-35B-A3B slot.

import Foundation
import Logging

/// Opt-in standing residency for a Qwen4-35B-A3B slot: acceleration only,
/// never a model-memory permit or an admission input.
///
/// Without a wired limit MLX's residency sets stay empty on this path, so every
/// command buffer must make the buffers it touches resident again. A ticket
/// cannot pick the weights by size: raising the limit adds the process's
/// tracked buffers (weights, the KV pool and MLX's cache) in no particular
/// order. So this is the GLM recipe (`GLM5NextWiredResidency`): the ticket asks
/// for the shared safe ceiling, min(physical memory − max(16 GiB, 10 %), the
/// recommended working set, the load cap), on the shared residency policy.
/// The bytes it wires are already counted, so token budgets are unchanged.
///
/// `DARKBLOOM_QWEN4_WIRED_RESIDENCY`: off by default while it is measured;
/// `1`, `on`, `true` or `yes` (any case, surrounding spaces ignored) holds the
/// ticket for a Qwen4-35B-A3B slot's lifetime. Any other value, and any other
/// model type, is off.
enum Qwen4WiredResidency {
    static let environmentKey = "DARKBLOOM_QWEN4_WIRED_RESIDENCY"
    /// Qwen4-35B-A3B's `model_type` values: the checkpoint's and its text
    /// configuration's. Flash-Next (`qwen4_exp`) is unchanged.
    static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    private static let onWords: Set<String> = ["1", "on", "true", "yes"]

    /// The serve log's copy of the slot's residency line (stderr, as
    /// `SDKFeatureDefaults.slotLogger`): the slot factory's own info sink is
    /// the unified log on the local server.
    static let slotLogger = Logging.Logger(label: "darkbloom.Qwen4WiredResidency")

    static func isEnabled(modelType: String?, environment: [String: String]) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            modelTypes.contains(type),
            let raw = environment[environmentKey]
        else { return false }
        return onWords.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Nil when off, without a KV budget, or when the host offers no positive
    /// safe ceiling (`GLM5NextWiredResidency.prepare`).
    static func prepare(
        modelType: String?, budget: GlobalKVCacheBudget?, environment: [String: String]
    ) -> GLM5NextWiredResidency? {
        guard let budget, isEnabled(modelType: modelType, environment: environment) else { return nil }
        return GLM5NextWiredResidency.prepare(budget: budget, enabled: true)
    }
}

extension EngineV2Bridge {
    /// Starts `residency` and keeps it until `shutdown()`. A start fault keeps
    /// the handle owned (`retainedFault`) and the slot serves as it does with
    /// the switch off. Returns the settled phase for the load log.
    func adoptQwen4WiredResidency(_ residency: GLM5NextWiredResidency) async
        -> GLM5NextWiredResidency.Phase
    {
        guard qwen4WiredResidency == nil else { return residency.currentPhase }
        qwen4WiredResidency = residency
        await residency.start()
        await residency.waitForSettlement()
        return residency.currentPhase
    }

    /// Ends the residency once the engine has drained. A ticket whose end
    /// faulted stays owned until the process exits, as GLM's does.
    func endQwen4WiredResidency() async {
        guard let residency = qwen4WiredResidency else { return }
        var result = await residency.end()
        if result == .pendingStart || result == .pendingEnd {
            await residency.waitForSettlement()
            result = await residency.end()
        }
        if result == .ended { qwen4WiredResidency = nil }
    }
}
