/// ProviderLoop -- idle-timeout model unload monitor.
///
/// Polls resident models and unloads those idle past the configured timeout
/// (default 60 minutes) to free GPU memory; reloads lazily on the next request.

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
#if canImport(os)
import os
#endif

extension ProviderLoop {
    // MARK: - Idle timeout

    /// Start the background idle-monitor task. Polls every minute; if
    /// `idleTimeoutMins` minutes have elapsed since the last inference
    /// activity AND no requests are in flight, the loaded model is
    /// unloaded to free GPU memory. The next inference request lazy-
    /// reloads it.
    ///
    /// `idleTimeoutMins == 0` disables the monitor entirely (model stays
    /// resident forever).
    internal func startIdleMonitor() {
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
        // Active control or explicit pause transfers idle-residency decisions
        // to Autopilot. Keeping the old timer as a second authority would
        // unload its warm floor each hour, followed by an immediate reload.
        // The configured idle policy resumes when control ends; accepted
        // commands retain ownership through the tick's mutation guard.
        guard !autopilotManagesResidency else {
            logger.info("Idle residency is managed by model autopilot; local idle timer paused")
            return
        }
        let timeoutMinutes = loopConfig.config.backend.idleTimeoutMins
        guard timeoutMinutes > 0 else {
            logger.info("Idle-timeout disabled (idle_timeout_mins=0)")
            return
        }

        let timeout = Duration.seconds(Int64(timeoutMinutes) * 60)
        let pollInterval = Duration.seconds(60)
        let me = self
        idleMonitorTask = Task {
            while !Task.isCancelled {
                try? await taskSleep( pollInterval)
                if Task.isCancelled { break }
                await me.tickIdleMonitor(timeout: timeout)
            }
        }
        logger.info("Idle monitor started (timeout: \(timeoutMinutes) min)")
    }

    /// Single tick: check each loaded model for idle timeout. Unloads any
    /// model that has no in-flight requests and has exceeded the timeout.
    /// Re-validates each candidate before unloading since `await unloadModel`
    /// is a suspension point that could allow new requests to arrive. An
    /// Autopilot placement hold defers the timeout to its expiry
    /// (`autopilotIdleSince`).
    internal func tickIdleMonitor(timeout: Duration) async {
        guard modelSwitchTask == nil, !modelSlots.isEmpty, !autopilotManagesResidency, autopilotCommand == nil else { return }

        let now = ContinuousClock.now

        var candidates: [String] = []
        let modelsWithInflight = Set(requestToModel.values)
        for (modelId, slot) in modelSlots {
            if modelsUnloading.contains(modelId) || isMTPUpgradeTargetRetained(modelId) { continue }
            let elapsed = now - autopilotIdleSince(modelId, lastInferenceAt: slot.lastInferenceAt)
            let hasInflight = modelsWithInflight.contains(modelId) || hasLocalReservation(modelId)
            if IdleTimeoutPolicy.shouldUnload(
                elapsed: elapsed,
                timeout: timeout,
                hasInflight: hasInflight,
                hasLoadedModel: true
            ) {
                candidates.append(modelId)
            }
        }

        for modelId in candidates {
            guard modelSwitchTask == nil else { return }
            guard !isMTPUpgradeTargetRetained(modelId) else { continue }
            let currentInflight = Set(requestToModel.values)
            guard autopilotCommand == nil, !autopilotManagesResidency,
                  !currentInflight.contains(modelId),
                  !hasLocalReservation(modelId),
                  !modelsUnloading.contains(modelId),
                  let slot = modelSlots[modelId] else { continue }

            // A settled operation can have placed a hold on this candidate
            // during an earlier candidate's unload.
            let elapsed = ContinuousClock.now - autopilotIdleSince(modelId, lastInferenceAt: slot.lastInferenceAt)
            guard IdleTimeoutPolicy.shouldUnload(
                elapsed: elapsed,
                timeout: timeout,
                hasInflight: false,
                hasLoadedModel: true
            ) else { continue }

            logger.info("Idle timeout exceeded (\(formatDuration(elapsed)) since last activity); unloading \(modelId)")
            // Recorded only once the unload happened: unloadModel declines when a request arrived meanwhile.
            if await unloadModel(modelId, forEviction: true) {
                noteResidencyUnload(modelId, cause: .idleTimeout)
            }
        }
    }

    private func formatDuration(_ duration: Duration) -> String {
        DurationFormatting.compact(Double(duration.components.seconds), spaced: false)
    }

}
