// Standing wired residency for a Qwen4-35B-A3B slot.

import Foundation
import Logging
import MLXLMCommon

/// Standing residency for a Qwen4-35B-A3B slot: acceleration only,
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
/// `DARKBLOOM_QWEN4_WIRED_RESIDENCY`: `1`, `on`, `true` or `yes` (any case,
/// surrounding spaces ignored) holds the ticket for a Qwen4-35B-A3B slot's
/// lifetime. Any other value, and any other model type, is off. On an M5 Ultra
/// with 256 GB or more that may serve other models too, unset means `1`
/// (`SDKFeatureDefaults.slotEnvironment`): on such a Mac a 500-token prompt's
/// first token took 250 ms instead of 80 ms once the model had not worked for
/// about 1 s, and it stays at 80 ms with the ticket. It keeps every model's
/// weights in the process resident, not only this one's.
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

    /// `DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS`: while the ticket is held, the
    /// engine submits one tiny command buffer after this long without GPU
    /// work (`EngineV2.setIdleResidencyHeartbeat`). The driver drops an idle
    /// process's residency sets after about 1.8-2.5 s without GPU work,
    /// residency sets or not (sd2), and the next request re-wires the whole
    /// slot (~+280 ms); a command buffer every 1 s held a 16 GiB set wired
    /// through 10 s of idle. Default 1000; `0` is off; other values are
    /// clamped to 100...1200 (only 1 s was measured; the earliest drop seen
    /// was at 1.8 s). Unparsable values keep the default.
    static let heartbeatEnvironmentKey = "DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS"
    static let defaultHeartbeatMilliseconds = 1000
    static let heartbeatMillisecondsRange = 100 ... 1200

    static func heartbeatInterval(environment: [String: String]) -> Duration? {
        guard let raw = environment[heartbeatEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
            let value = Int(raw)
        else { return .milliseconds(defaultHeartbeatMilliseconds) }
        if value == 0 { return nil }
        return .milliseconds(
            min(max(value, heartbeatMillisecondsRange.lowerBound), heartbeatMillisecondsRange.upperBound))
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

/// Default-on idle Metal residency heartbeat for all resident non-native-shutdown
/// `EngineV2` slots.
///
/// macOS Metal drops an idle process's residency sets after ~1.8–2.5 s without
/// GPU work, forcing the next request to re-wire model weights (~200–300 ms
/// Token-1 stall). Submitting one tiny command buffer every 1,000 ms of
/// continuous idle (`EngineV2.setIdleResidencyHeartbeat`) keeps Metal residency
/// warm across all resident `EngineV2` models. It keeps only what a residency
/// set holds: without a wired limit or ticket the sets are empty and the
/// weights are let go after about 1 s all the same.
///
/// `DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT`: on by default (`1000 ms`); set to
/// `0`, `off`, `false`, or `no` (trimmed, case-insensitive) to disable.
enum IdleResidencyHeartbeat {
    static let environmentKey = "DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT"
    static let defaultHeartbeatMilliseconds = 1000
    static let defaultInterval: Duration = .milliseconds(defaultHeartbeatMilliseconds)
    private static let offWords: Set<String> = ["0", "off", "false", "no"]

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !offWords.contains(raw)
    }

    static func heartbeatInterval(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Duration? {
        isEnabled(environment: environment) ? defaultInterval : nil
    }
}

extension EngineV2Bridge {
    /// Starts the universal idle Metal residency heartbeat on a resident
    /// non-native-shutdown `EngineV2` slot. Skips native-shutdown engines
    /// (`tracksNativeShutdown` / `glm5NextNativeOwner != nil`), slots already
    /// driven by `qwen4ResidencyHeartbeat`, and non-`EngineV2` test engines.
    /// Returns true when the heartbeat was enabled on the engine.
    @discardableResult
    func adoptIdleResidencyHeartbeat(_ interval: Duration?) -> Bool {
        guard !tracksNativeShutdown,
            glm5NextNativeOwner == nil,
            qwen4ResidencyHeartbeat == nil,
            let interval,
            let engine = ownedEngine as? EngineV2
        else { return false }
        idleResidencyHeartbeat = interval
        if !idleResidencyHeartbeatPaused {
            engine.setIdleResidencyHeartbeat(interval: interval)
        }
        return true
    }

    /// Starts `residency` and keeps it until `shutdown()`. A start fault keeps
    /// the handle owned (`retainedFault`) and the slot serves as it does with
    /// the switch off. Once it is held, the engine's idle residency heartbeat
    /// runs at `heartbeat` (nil: none). Returns the settled phase for the load
    /// log.
    func adoptQwen4WiredResidency(_ residency: GLM5NextWiredResidency, heartbeat: Duration? = nil) async
        -> GLM5NextWiredResidency.Phase
    {
        guard qwen4WiredResidency == nil else { return residency.currentPhase }
        qwen4WiredResidency = residency
        await residency.start()
        await residency.waitForSettlement()
        let phase = residency.currentPhase
        if phase == .held, let heartbeat, let engine = ownedEngine as? EngineV2 {
            qwen4ResidencyHeartbeat = heartbeat
            idleResidencyHeartbeat = heartbeat
            if !idleResidencyHeartbeatPaused {
                engine.setIdleResidencyHeartbeat(interval: heartbeat)
            }
        }
        return phase
    }

    /// Temporarily pauses or resumes an active idle Metal residency heartbeat
    /// (universal or Qwen4 wired) without clearing its configured interval.
    /// Used while an Autopilot command or model load owns memory reclamation
    /// so surviving slots do not keep Metal residency sets warm while macOS
    /// reclaims victim pages, then resumes cleanly when the transition finishes.
    func setIdleResidencyHeartbeatPaused(_ paused: Bool) {
        guard idleResidencyHeartbeatPaused != paused else { return }
        idleResidencyHeartbeatPaused = paused
        guard let interval = idleResidencyHeartbeat,
            let engine = ownedEngine as? EngineV2
        else { return }
        engine.setIdleResidencyHeartbeat(interval: paused ? nil : interval)
    }

    /// Stops any active idle residency heartbeat (universal or Qwen4 wired),
    /// before the engine shuts down or unloads.
    func stopIdleResidencyHeartbeat() {
        idleResidencyHeartbeatPaused = false
        guard idleResidencyHeartbeat != nil || qwen4ResidencyHeartbeat != nil else { return }
        (ownedEngine as? EngineV2)?.setIdleResidencyHeartbeat(interval: nil)
        idleResidencyHeartbeat = nil
        qwen4ResidencyHeartbeat = nil
    }

    /// Stops the engine's idle residency heartbeat, before the engine shuts down.
    func stopQwen4ResidencyHeartbeat() {
        stopIdleResidencyHeartbeat()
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
