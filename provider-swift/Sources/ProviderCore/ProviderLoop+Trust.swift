/// ProviderLoop -- trust status persistence.
///
/// Persists daemon state and reacts to coordinator `trust_status`. This runtime
/// path never collects or uploads unified logs. Support reports remain an
/// explicit operator action through the separate `darkbloom report` command.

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
    // MARK: - Trust Status

    /// Handle a trust_status message from the coordinator.
    /// Assembles the current daemon state and writes it to the state file so the
    /// CLI (`status`/`doctor`) can read live state + the latest trust reason.
    /// Best-effort and cheap; safe to call from the trust handler and the
    /// periodic capacity loop.
    internal func writeDaemonState() {
        let state = currentDaemonState()
        let url = daemonStateFileOverride ?? DaemonStateFile.path()
        guard providerTelemetryDaemonStateGate.enabled else {
            DaemonStateFile.write(state, to: url)
            return
        }
        guard providerTelemetryDaemonStateGate.shouldWrite(state) else { return }
        if !DaemonStateFile.write(state, to: url) {
            providerTelemetryDaemonStateGate.writeFailed()
        }
    }

    /// The snapshot `writeDaemonState` persists. Split out so a test can
    /// assert its contents without a global `DARKBLOOM_STATE_FILE` override
    /// racing every other suite.
    internal func currentDaemonState() -> DaemonState {
        let cap = state.backendCapacity
        var snapshot = DaemonState(
            pid: getpid(),
            processIdentity: ProcessIdentity.current(),
            version: ProviderCore.version,
            writtenAt: Date().timeIntervalSince1970,
            startedAt: startedAtEpoch,
            attestationPublicKey: signer?.publicKeyBase64,
            trust: lastTrustStatus,
            runtimeIntegrity: lastRuntimeIntegrity,
            coordinatorURL: loopConfig.coordinatorURL,
            currentModel: state.currentModel,
            warmModels: state.warmModels,
            advertisedModels: advertisedModels.keys.sorted(),
            servingSelection: ordinaryServingModelIDs.sorted(),
            registeredModels: state.registeredModels,
            enabledModelsAtStart: loopConfig.config.backend.enabledModels,
            enabledModelsAtLastSwitch: enabledModelsAtLastSwitch,
            evictionExclusions: evictionExclusionRecords(),
            startupPreloadPendingModels: startupPreloadPendingModels,
            selectedModelRecovery: selectedModelRecoveryReport(),
            inferenceActive: state.inferenceActive,
            runningRequests: runningRequests,
            requestWorkPending: DaemonWorkPosture.hasPendingRequest(
                inflight: hasInflightWork, capacity: cap),
            loadTransitionActive: isLoadingAny || !modelsLoading.isEmpty
                || !startupPreloadPendingModels.isEmpty
                || mtpStagingReservations.hasRetainedTargets
                || cap?.slots.contains { $0.state == "reloading" } == true,
            lifecycle: lifecycleStatus,
            modelSwitch: modelSwitchStatus,
            configPath: loopConfig.configPath?.path,
            runtimeCapabilities: loopConfig.runtimeCapabilities.map(\.rawValue).sorted(),
            stats: DaemonState.Stats(
                requestsServed: stats.requestsServed,
                tokensGenerated: stats.tokensGenerated,
                usageGaps: stats.usageGaps,
                promptTokensProcessed: self.stats.promptTokensProcessed,
                cachedInputTokens: self.stats.cachedInputTokens,
                reasoningTokens: self.stats.reasoningTokens,
                cancellationsPartialComplete: stats.cancellationsPartialComplete,
                endedEarly: stats.endedEarly,
                promptCacheSkippedToolCallNull: stats.promptCacheSkippedToolCallNull,
                promptCacheSkippedToolUnionType: stats.promptCacheSkippedToolUnionType,
                promptCacheSkippedToolRawSchema: stats.promptCacheSkippedToolRawSchema,
                promptCacheSkippedUnsealedScope: stats.promptCacheSkippedUnsealedScope
            ),
            capacity: cap.map {
                DaemonState.Capacity(
                    totalMemoryGb: $0.totalMemoryGb,
                    gpuMemoryActiveGb: $0.gpuMemoryActiveGb,
                    gpuMemoryCacheGb: $0.gpuMemoryCacheGb,
                    loadUsableGb: $0.loadUsableGb,
                    loadHeadroomGb: $0.loadHeadroomGb,
                    freeForLoadGb: $0.freeForLoadGb,
                    loadTransitionActive: isLoadingAny || !modelsLoading.isEmpty
                        || !startupPreloadPendingModels.isEmpty
                        || mtpStagingReservations.hasRetainedTargets
                        || $0.slots.contains { $0.state == "reloading" },
                    modelActivity: nil,
                    activityObservedAt: nil)
            },
            lastModelLoadError: lastModelLoadError,
            // Joined at WRITE time, not at sample time: a refused explicit
            // paged request builds no engine, so its only trace is
            // `lastModelLoadError` — and `recordModelLoadError` writes the
            // state file immediately, before the next capacity refresh.
            slots: DaemonSlotPostureBuilder.build(
                live: lastLiveSlotPostures,
                requestedGlobal: loopConfig.config.backend.engineV2KVBackend,
                requestedByModel: loopConfig.config.backend.engineV2KVBackendByModel,
                lastModelLoadError: lastModelLoadError,
                desiredModels: desiredModelsForPosture(),
                // Expiry follows THIS box's idle-unload horizon, not the
                // default: 0 (unload disabled) never expires by age, a
                // longer-than-default timeout keeps evidence just as long.
                failureMaxAge: DaemonSlotPostureBuilder.failureMaxAge(
                    idleTimeoutMins: loopConfig.config.backend.idleTimeoutMins)),
            coordinatorConnection: coordinatorConnection,
            appAttest: appAttestLocalStatus,
            autopilot: state.modelAutopilot,
            autopilotPhase: autopilotPhase,
            autopilotOperation: autopilotOperationView,
            addonHold: addonHoldSnapshot,
            meFirst: meFirst?.snapshot(darkbloomRequestsFinishing: 0),
            localAPIFailure: localEndpointFailure,
            bootSecurityHold: bootSecurityHoldKinds,
            // This process's own reading: the one the coordinator's serving-volume rule judges.
            servingVolumeRefusal: ServingVolumeCheck.redactedRefusal(ServingVolumeCheck.liveAtStart),
            pressure: state.pressure,
            pressureShedRefusals: pressureShedRefusals == 0 ? nil : pressureShedRefusals
        )
        snapshot.recentUnloads = recentUnloads.isEmpty ? nil : recentUnloads
        snapshot.localAPIStarting = awaitsLocalAPI ? true : nil
        return snapshot
    }

    /// The set of models this daemon still wants to serve, for the
    /// synthetic failed-slot suppression in `DaemonSlotPostureBuilder`.
    /// nil when `enabled_models` is empty — that config serves ANY
    /// downloaded or coordinator-pushed model, so membership proves
    /// nothing and the builder falls back to age expiry alone. When the
    /// allowlist is set, the pinned `model` and `preload_models` join it,
    /// and so does the LIVE advertised set: a daemon launched with
    /// `--model X` or `--all` deliberately selects models OUTSIDE
    /// `enabled_models` (the launch path seeds them into
    /// `loopConfig.models` → `advertisedModels`, and background prefetch
    /// appends more at runtime) while the config object passed in here is
    /// unchanged — a failed load of such a model is a real refusal the
    /// operator asked to see, and must never be suppressed as "undesired"
    /// by a config filter the launch flags overrode.
    internal func desiredModelsForPosture() -> Set<String>? {
        let backend = loopConfig.config.backend
        guard !backend.enabledModels.isEmpty else { return nil }
        var desired = Set(backend.enabledModels)
        desired.formUnion(backend.preloadModels)
        if let pinned = backend.model { desired.insert(pinned) }
        desired.formUnion(advertisedModels.keys)
        return desired
    }

    /// Records a model-load failure for the diagnostics state file so the
    /// operator sees the exact "Insufficient memory …" text in `doctor`.
    internal func recordModelLoadError(model: String, message: String) {
        GLM5NextWiredLimitNotice.report(failureMessage: message, modelID: model)
        lastModelLoadError = DaemonState.ModelLoadError(
            model: model, message: message, at: Date().timeIntervalSince1970)
        writeDaemonState()
    }

    internal func clearConnectionAuthorization() {
        // A credential may survive reconnect; a serving lease never does.
        // Clear even the legacy diagnostic so a fresh snapshot cannot make a
        // previous connection's readiness look current.
        lastTrustStatus = nil
        lastRuntimeIntegrity = nil
        writeDaemonState()
    }

    /// Records a coordinator `runtime_status{verified:false}` mismatch for
    /// `status`/`doctor`, mirroring `handleTrustStatus`'s cache + persist
    /// pattern. The coordinator never sends `verified:true`; a recorded
    /// mismatch is cleared only by `clearConnectionAuthorization()` or by
    /// aging out (`StatusCommand.runtimeIntegrityStatusLine`).
    internal func recordRuntimeOutdated(mismatches: [RuntimeMismatch]) {
        lastRuntimeIntegrity = DaemonState.RuntimeIntegrity(
            status: "outdated",
            mismatchCount: mismatches.count,
            mismatches: mismatches,
            receivedAt: Date().timeIntervalSince1970)
        writeDaemonState()
    }

    internal func handleTrustStatus(trustLevel: String, status: String, reason: String,
                                    authorization: ProviderAuthorizationStatus? = nil,
                                    receivedAt: Double = Date().timeIntervalSince1970) {
        let previous = lastTrustStatus
        if previous?.trustLevel != trustLevel || previous?.status != status || previous?.reason != reason
            || !ProviderAuthorizationStatus.sameDiagnosticDecision(previous?.authorization, authorization) {
            logger.info("Trust status update: level=\(trustLevel) status=\(status) path=\(authorization?.path ?? "legacy")")
        }

        // Cache + persist so `darkbloom status`/`doctor` can show the operator
        // the coordinator's reason (otherwise it is only in the logs).
        lastTrustStatus = DaemonState.Trust(
            trustLevel: trustLevel, status: status, reason: reason,
            receivedAt: receivedAt, authorization: authorization)
        writeDaemonState()
        recordAppAttestVerifiedIfGranted(authorization, at: receivedAt)
    }

}
