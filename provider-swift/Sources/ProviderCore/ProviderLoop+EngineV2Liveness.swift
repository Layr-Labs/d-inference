/// ProviderLoop -- wedge self-recovery for v2 slots (v0.7.5 §1.10).
///
/// Port of the legacy `BatchScheduler+Liveness.selfRestartForRecovery`
/// (wedge verdict → full engine reload) onto the one-engine slot shape.
/// The v2 engine detects wedges (`WedgeMonitor` + `stepsExecuted` flatline
/// → heartbeat state "crashed") but a wedged CBv2 step loop cannot heal
/// itself; this driver HEALS by rebuilding the engine over the RETAINED
/// container — the weights stay resident, so recovery costs an engine
/// construction, not a multi-minute weight reload (much cheaper than the
/// legacy full `loadModel` restart).
///
/// State machine, driven from the capacity-refresh tick (heartbeat/2
/// cadence — the same place the wedge verdict already surfaces via
/// `updateAggregateCapacity` → `backendSlotCapacity`):
///
///   serving ──confirmed wedge (≥120s stall + step flatline)──▶ recovering
///     recovering: telemetry `engine_v2_self_restart` (ERROR)
///                 → old bridge marked "reloading" (heartbeat honesty)
///                 → drain: cancel pumps + bounded engine drain
///                 → rebuild engine+bridge over the SAME container, preserving
///                   target-only posture or moving the already-bound assistant
///                 → if assistant revalidation fails, atomically install
///                   target-only sizing/status and re-slice the freed bytes
///                 → swap the ModelSlot's bridge → serving
///     recovering ──rebuild throws──▶ unload (fail loud: slot gone, the
///                 coordinator's heartbeat view drops it and routes around)
///   serving ──second confirmed wedge INSIDE the 120s cooldown──▶ unload
///                 (legacy `livenessRestartCooldown` semantic: never
///                 thrash rebuilds; requests 503 / deroute instead)
///
/// Native MiMo slots retire instead of rebuilding. A Nemotron Super slot
/// leaves serving at once and retires in a task of its own: bridge
/// shutdown first (no wedged row would ever drain), bounded by
/// `nemotronSuperWedgeRetirementBound` (past it, a retained fault), and
/// its reload is refused for the same 120s cooldown.
///
/// Serialization: the drain→rebuild→swap stretch holds the RE-SLICE GATE
/// (grants are read + re-granted across suspension points — a concurrent
/// load's shrink or an unload's regrow must never interleave, or the
/// rebuilt engine would carry a stale grant and Σ(grants) ≤ budget could
/// break). Eviction/idle-unload of the recovering slot is prevented by a
/// synthetic in-flight pin in `requestToModel` (the same signal every
/// eviction filter and the idle monitor already honor); explicit unloads
/// (retirement, shutdown) win by design — every suspension point re-checks
/// slot identity and aborts the swap if the slot vanished or was replaced.
///
/// Requests DURING the window (the slot stays installed — same as the
/// legacy reload): a NEW submission after the drain is rejected by the
/// engine with the shutdown sentinel, which the bridge maps to the
/// canonical queue-full message → 429 + Retry-After (retryable capacity,
/// pre-content — the coordinator reroutes invisibly; pinned by test). The
/// requests already IN FLIGHT at drain are the wedged ones — hanging with
/// zero content for ≥ 120s — and get teardown terminals exactly as the
/// legacy restart's abort gave them; their consumers were already
/// rerouted by pre-content failover when the wedge began, and the
/// heartbeat has been derouting the slot ("crashed" from 10s, then
/// "reloading") the whole time.
///
/// Config/env parity with legacy: NONE — the legacy watchdog had no
/// env/config gate (always on, 120s wedge threshold from the pending
/// timeout, 120s restart cooldown); this port keeps all three semantics
/// and adds no new knobs.

import Foundation
import MLX
#if canImport(os)
import os
#endif

extension ProviderLoop {

    /// Minimum spacing between recovery attempts per model — the legacy
    /// `livenessRestartCooldown`. A second confirmed wedge inside this
    /// window unloads the slot instead of rebuilding again.
    internal static let engineV2RecoveryCooldown: Duration = .seconds(120)

    /// Key prefix for the synthetic `requestToModel` pin a recovery holds
    /// (see below). Namespaced so cancellation paths can recognize pins:
    /// they are NOT inflight requests and must survive a mass cancel
    /// (`cancelAllInflight` preserves entries with this prefix).
    internal static let engineV2RecoveryPinPrefix = "engine-v2-recovery:"

    /// One liveness pass over every live v2 slot. Called from the
    /// capacity-refresh tick; `now` is injectable so tests can drive the
    /// 120s thresholds without waiting.
    internal func recoverWedgedEngineV2Slots(now: ContinuousClock.Instant = .now) async {
        guard autopilotCommand == nil else { return }
        guard hasEngineV2Slots, !isShuttingDown else { return }
        for modelId in modelSlots.keys.sorted() {
            await recoverEngineV2SlotIfWedged(modelId: modelId, now: now)
        }
    }

    /// Check one slot's confirmed-wedge verdict and run the recovery state
    /// machine for it. See the file header for the states.
    internal func recoverEngineV2SlotIfWedged(
        modelId: String, now: ContinuousClock.Instant
    ) async {
        guard autopilotCommand == nil, !engineV2RecoveryInProgress.contains(modelId) else { return }
        // Native construction is one-shot. Refuse before binding a whole slot,
        // moving/releasing its assistant or attempting a warm replacement.
        if nativeMiMoLoads[modelId] != nil
            || modelSlots[modelId].flatMap({ Self.nativeMiMoLoad(in: $0.modelContainer) }) != nil {
            guard !modelsLoading.contains(modelId), !modelsUnloading.contains(modelId),
                let bridge = modelSlots[modelId]?.engineV2,
                await bridge.confirmedWedgeForRecovery(now: now),
                modelSlots[modelId]?.engineV2 === bridge,
                autopilotCommand == nil else { return }
            recordModelLoadError(model: modelId,
                                 message: "Native MiMo slot failed; confirmed retirement or process restart required")
            _ = await retireNativeMiMoOwner(modelID: modelId)
            return
        }
        // The Super owner is never rebuilt warm: a confirmed wedge retires it,
        // joined off this tick and bounded (`retireWedgedNemotronSuperSlot`).
        if isNemotronSuperSlot(modelId) {
            guard !modelsLoading.contains(modelId), !modelsUnloading.contains(modelId),
                let bridge = modelSlots[modelId]?.engineV2,
                await bridge.confirmedWedgeForRecovery(now: now),
                modelSlots[modelId]?.engineV2 === bridge, autopilotCommand == nil else { return }
            await retireWedgedNemotronSuperSlot(modelId, now: now)
            return
        }
        guard nativeMiMoAllowsReclamation() else { return }
        guard let slot = modelSlots[modelId],
            !modelsUnloading.contains(modelId),
            !modelsLoading.contains(modelId)
        else { return }
        let bridge = slot.engineV2

        guard await bridge.confirmedWedgeForRecovery(now: now) else { return }
        // Re-validate after the verdict's suspension: an unload/reload may
        // have swapped the slot while we awaited the bridge actor.
        guard autopilotCommand == nil, !engineV2RecoveryInProgress.contains(modelId), modelSlots[modelId]?.engineV2 === bridge,
            !modelsUnloading.contains(modelId),
            !modelsLoading.contains(modelId),
            !isShuttingDown
        else { return }

        engineV2RecoveryInProgress.insert(modelId)
        defer { engineV2RecoveryInProgress.remove(modelId) }

        // GLM cannot be rebuilt in place (one-shot native contract; no
        // target-only fallback). Unload retires it through its native owner.
        if await bridge.hasGLM5NextNativeOwner || GLM5NextPromptPolicy.applies(modelType: slot.modelType) {
            let recoveryPin = Self.engineV2RecoveryPinPrefix + modelId
            requestToModel[recoveryPin] = modelId
            defer { requestToModel.removeValue(forKey: recoveryPin) }
            logger.error("engine_v2 liveness: GLM slot \(modelId) wedged — unloading through its native owner")
            recordModelLoadError(model: modelId,
                message: "GLM engine wedged; in-place recovery is unsupported — slot unloaded")
            await unloadModel(modelId)
            return
        }

        // Cooldown: a second confirmed wedge within 120s of the last
        // recovery ATTEMPT means the rebuild did not stick — stop
        // thrashing and fail loud: unload the slot (heartbeats drop it,
        // the coordinator routes around; stray requests 503 through the
        // load path until a later lazy reload gets a fresh chance).
        if let last = engineV2LastRecoveryAt[modelId],
            now - last < Self.engineV2RecoveryCooldown {
            // Own this emergency unload before telemetry suspends, so a new
            // autopilot plan cannot mistake the slot for an idle resident.
            let recoveryPin = Self.engineV2RecoveryPinPrefix + modelId
            requestToModel[recoveryPin] = modelId
            defer { requestToModel.removeValue(forKey: recoveryPin) }
            logger.error(
                "engine_v2 liveness: \(modelId) wedged again inside the recovery cooldown — unloading (fail loud)")
            await bridge.emitSelfRestartTelemetry(
                operation: "engine_v2_self_restart_cooldown_unload",
                severity: .error,
                message: "engine_v2: wedged again inside the recovery cooldown — unloading",
                now: now)
            recordModelLoadError(
                model: modelId,
                message: "engine wedged twice within \(Self.engineV2RecoveryCooldown) — slot unloaded")
            await unloadModel(modelId)
            return
        }
        engineV2LastRecoveryAt[modelId] = now

        // Pin the slot as in-flight for the whole recovery so the idle
        // monitor and every eviction filter (they all key off
        // `requestToModel`) leave it alone mid-swap.
        let pinId = Self.engineV2RecoveryPinPrefix + modelId
        requestToModel[pinId] = modelId
        defer { requestToModel.removeValue(forKey: pinId) }

        logger.error(
            "engine_v2 liveness: confirmed wedge on \(modelId) — rebuilding the engine over the retained container")
        await bridge.emitSelfRestartTelemetry(
            operation: "engine_v2_self_restart",
            severity: .error,
            message: "engine_v2: confirmed step wedge — self-restarting engine to recover",
            now: now)

        // Grant mutations ahead: serialize against loads' shrink→build→
        // install stretches and unloads' regrows.
        await acquireResliceGate()
        guard modelSlots[modelId]?.engineV2 === bridge, !isShuttingDown else {
            // The slot vanished / was replaced while we waited for the
            // gate (explicit unload or retirement won the race) — nothing
            // left to recover. (`beginRecoveryReload` has not run yet, so
            // no reloading flag needs clearing.)
            releaseResliceGate()
            return
        }

        // Heartbeats report "reloading" from here until the swap (the old
        // bridge stays registered in the runtime for exactly that reason).
        let deviceActivity = kvBudget.serviceBudget.beginUnboundedActivity()
        defer { deviceActivity.finish() }
        await bridge.beginRecoveryReload()

        // An unchanged posture keeps the slot's CURRENT TOTAL grant
        // (engine ceiling + prefix-cache budget, `slotKVBytesClaim` —
        // T-041) — recovery is not a re-slice; co-resident slots' grants
        // are untouched and Σ(claims) ≤ fleet budget is preserved by
        // construction. The factory re-runs the SAME deterministic carve
        // over this total (same model, same environment ⇒ same split), so
        // the rebuilt slot reproduces grant + carve; the cache itself
        // restarts empty (its KV died with the wedged engine).
        let grant = await bridge.slotKVBytesClaim()
        // The slot grant last requested of the wedged bridge (before any
        // carve), carried into the rebuilt one before it is published: the
        // sub-floor predicate reads it, and a fresh bridge has none until
        // its first resize.
        let requestedGrant = await bridge.lastRequestedKVBytesCapacity

        // Move, never duplicate, the slot-owned assistant. A target-only slot
        // yields nil and cannot discover or activate an artifact during recovery.
        // If rebuilding fails, this local remains the sole owner and is released
        // on the failure path below.
        var recoveryAssistant = slot.engineBundle.takeAssistantForRecovery()

        // Drain: cancel the bridge's pump tasks (in-flight requests get
        // their teardown terminal + shared-KV release) and drain the
        // engine — BOUNDED by the engine's shutdown timeout (a wedged
        // queue force-finishes streams instead of hanging forever).
        await bridge.shutdown()
        clearCacheAfterConfirmedNativeOwnership()

        let rebuildStartedAt = ContinuousClock.now
        do {
            let slotLogger = logger
            let modelDirectory = ModelScanner.resolveLocalPath(modelID: modelId)
            var prepared = try await EngineV2SlotFactory.prepareRecoveryModel(
                modelId: modelId,
                isVLM: slot.isVLM,
                modelDirectory: modelDirectory,
                container: slot.modelContainer,
                previousArtifact: slot.engineBundle.mtpArtifact,
                previousStatus: slot.engineBundle.mtpStatus,
                assistant: recoveryAssistant,
                emitTelemetry: engineV2SlotHooks?.emitTelemetry,
                logInfo: { slotLogger.info($0) },
                logWarning: { slotLogger.warning($0) })
            if prepared.assistant == nil {
                recoveryAssistant?.release()
                recoveryAssistant = nil
            }
            var rebuiltSizing = slot.sizing.replacingAuxiliaryWeightBytes(
                prepared.assistantBytes)
            var rebuildPreparation = SpecDecPreparation(
                artifact: prepared.mtpArtifact, status: prepared.mtpStatus)
            var newBundle = try await makeEngineV2BundleForSlot(
                modelId: modelId,
                modelType: slot.modelType,
                isVLM: slot.isVLM,
                modelDirectory: modelDirectory,
                container: slot.modelContainer,
                tokenizer: slot.tokenizer,
                sizing: rebuiltSizing,
                kvBytesCapacity: grant,
                specDecPreparation: rebuildPreparation,
                preparedModel: prepared,
                modelArtifactSHA256: slot.modelArtifactSHA256,
                cacheEligibleWeightHash: slot.cacheEligibleWeightHash,
                requestedKVBytesCapacity: requestedGrant)
            // The replacement bundle now owns the moved handle.
            recoveryAssistant = nil
            var newBridge = newBundle.bridge
            // makeEngineV2BundleForSlot re-registered `newBridge` in
            // engineV2Runtime (replacing the old bridge's entry).

            clearCacheAfterConfirmedNativeOwnership()
            var postBuildServeable = KVHeadroomProbe.postBuildServeable(
                kvBackendKind: newBridge.kvBackendKind,
                pagedPoolBytes: await newBridge.kvBackendPoolBytes(),
                activationReserveBytes: resolvedActivationReserveBytes,
                configReserveBytes: resolvedConfigReserveBytes,
                measuredHeadroomBytes: engineV2SlotHooks?.measuredKVHeadroomBytes)
            // Scripted hook engines are not concrete EngineV2 instances and
            // cannot expose MTP metrics; their prepared bundle status is the
            // test seam's runtime truth. Production still requires live metrics.
            let runtimeMTPActive: Bool
            if engineV2SlotHooks != nil {
                runtimeMTPActive = newBundle.mtpStatus.active
            } else {
                runtimeMTPActive = await newBridge.mtpStatusSnapshot().active
            }
            if newBundle.mtpStatus.active,
                !postBuildServeable || !runtimeMTPActive
            {
                let reason: MTPFallbackReason = runtimeMTPActive
                    ? .assistantPostBuildHeadroom : .engineInactive
                logger.warning(
                    "mtp: model=\(modelId) recovery fallback reason=\(reason.rawValue); rebuilding target-only")
                await engineV2Runtime.unregister(modelId: modelId)
                await newBridge.shutdown()
                newBundle.releaseAssistant()
                clearCacheAfterConfirmedNativeOwnership()
                rebuildPreparation = rebuildPreparation.fallingBack(reason)
                prepared = try prepared.fallingBack(reason)
                rebuiltSizing = slot.sizing.replacingAuxiliaryWeightBytes(0)
                newBundle = try await makeEngineV2BundleForSlot(
                    modelId: modelId,
                    modelType: slot.modelType,
                    isVLM: slot.isVLM,
                    modelDirectory: modelDirectory,
                    container: slot.modelContainer,
                    tokenizer: slot.tokenizer,
                    sizing: rebuiltSizing,
                    kvBytesCapacity: grant,
                    specDecPreparation: rebuildPreparation,
                    preparedModel: prepared,
                    modelArtifactSHA256: slot.modelArtifactSHA256,
                    cacheEligibleWeightHash: slot.cacheEligibleWeightHash,
                    requestedKVBytesCapacity: requestedGrant)
                newBridge = newBundle.bridge
                clearCacheAfterConfirmedNativeOwnership()
                postBuildServeable = KVHeadroomProbe.postBuildServeable(
                    kvBackendKind: newBridge.kvBackendKind,
                    pagedPoolBytes: await newBridge.kvBackendPoolBytes(),
                    activationReserveBytes: resolvedActivationReserveBytes,
                    configReserveBytes: resolvedConfigReserveBytes,
                    measuredHeadroomBytes: engineV2SlotHooks?.measuredKVHeadroomBytes)
            }
            if !postBuildServeable {
                await engineV2Runtime.unregister(modelId: modelId)
                await newBridge.shutdown()
                newBundle.releaseAssistant()
                clearCacheAfterConfirmedNativeOwnership()
                throw InferenceError.modelLoadFailed(
                    "engine_v2 self-restart of '\(modelId)' left insufficient KV headroom")
            }

            let rebuildElapsed = ContinuousClock.now - rebuildStartedAt
            let rebuildMs = Int64(
                (Double(rebuildElapsed.components.seconds) * 1000.0
                    + Double(rebuildElapsed.components.attoseconds) / 1e15).rounded())
            await newBridge.recordModelLoadTime(ms: max(0, rebuildMs))

            guard modelSlots[modelId]?.engineV2 === bridge, !isShuttingDown else {
                // The slot was torn down while the engine rebuilt (explicit
                // unload/retirement or shutdown). Abort the swap: retire
                // our runtime registration and drain the never-served
                // fresh bridge; whoever removed the slot owns the rest.
                // Unregister BEFORE releasing the gate — registrations only
                // happen under the gate, so this ordering can never strip a
                // successor load's fresh registration by model id.
                await engineV2Runtime.unregister(modelId: modelId)
                await newBridge.shutdown()
                newBundle.releaseAssistant()
                clearCacheAfterConfirmedNativeOwnership()
                releaseResliceGate()
                logger.warning(
                    "engine_v2 liveness: \(modelId) was unloaded mid-recovery — rebuilt engine discarded")
                return
            }

            modelSlots[modelId] = ModelSlot(
                engineBundle: newBundle,
                modelContainer: slot.modelContainer,
                tokenizer: slot.tokenizer,
                sizing: rebuiltSizing,
                modelArtifactSHA256: slot.modelArtifactSHA256,
                cacheEligibleWeightHash: slot.cacheEligibleWeightHash,
                isVLM: slot.isVLM,
                modelType: slot.modelType,
                lastInferenceAt: .now,
                loadedAt: slot.loadedAt
            )
            if rebuiltSizing.auxiliaryWeightBytes != slot.sizing.auxiliaryWeightBytes {
                // The assistant bytes just left residency. Publish the new
                // target-only posture and recompute every live grant while the
                // same re-slice gate still excludes loads and unload regrows.
                await resliceGrowSurvivorsLocked()
            }
            releaseResliceGate()

            await newBridge.emitSelfRestartTelemetry(
                operation: "engine_v2_self_restart_complete",
                severity: .info,
                message: "engine_v2: self-restart complete (engine rebuilt over retained container)",
                durationMs: max(0, rebuildMs),
                now: now)
            logger.info(
                "engine_v2 liveness: \(modelId) recovered — engine rebuilt in \(max(0, rebuildMs)) ms with its retained \(grant) B KV grant")
            syncWarmModelState()
            await updateAggregateCapacity()
        } catch {
            recoveryAssistant?.release()
            // Rebuild failed (refusal telemetry already fired inside the
            // factory). The slot cannot serve — fail loud: unload it so
            // heartbeats stop advertising and the coordinator reroutes.
            releaseResliceGate()
            let message =
                "engine_v2 self-restart of '\(modelId)' failed to rebuild the engine: \(error) — unloading"
            logger.error("\(message)")
            await bridge.emitSelfRestartTelemetry(
                operation: "engine_v2_self_restart_failed",
                severity: .error,
                message: "engine_v2: self-restart failed to rebuild the engine — unloading",
                now: now)
            recordModelLoadError(model: modelId, message: message)
            await unloadModel(modelId)
        }
    }
}
