/// ProviderLoop -- request cancellation + in-flight drain.
///
/// Coordinator/local cancellation, cancel-all on disconnect, per-request
/// cleanup, and the bounded in-flight drain used during shutdown/update.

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
    // MARK: - Cancellation

    /// `localCause` says why this Mac cancels a request itself; a coordinator
    /// cancel's cause is its reason (`routeCoordinatorCancel`). A local
    /// cancel that names no cause is never counted as paid.
    internal func handleCancellation(
        requestId: String, receivedFromCoordinator: Bool = true,
        localCause: InferenceEarlyEndCause? = nil,
        afterNativeCancellationAssociationErasureForTesting: (@Sendable () async -> Void)? = nil
    ) async {
        logger.info("Cancelling request: \(requestId)")
        let hadInflightTask = inflightTasks[requestId] != nil
        let hadModelReservation = requestToModel[requestId] != nil
        if receivedFromCoordinator && (hadInflightTask || hadModelReservation) {
            stats.incrementCancellationsReceived()
        }
        if receivedFromCoordinator, acceptedLifecycleRequests.contains(requestId),
            coordinatorCancelledAt[requestId] == nil {
            coordinatorCancelledAt[requestId] = .now
        }
        // Profiler: stamp cancel receipt and derive the lifecycle stage from
        // the stamps present right now (one lock). The stage counters count
        // COORDINATOR cancels only — a disconnect-driven cancel-all is not
        // a client decision.
        let profile = inflightProfiles[requestId]
        if let profile,
            let stage = profile.markCancelReceived(),
            receivedFromCoordinator
        {
            stats.incrementCancelStage(stage)
        }

        // MLXLMServer mints an internal request id before submitting to the
        // EngineV2 bridge, so the coordinator id held here may not match the
        // id the engine tracks. Cancelling only by coordinator id can therefore
        // be a no-op.
        //
        // Instead, rely on Task cancellation propagation:
        //
        //   ProviderLoop.task.cancel()
        //     -> `for try await frame in frames` raises CancellationError
        //     -> the detached task exits, the `frames` AsyncThrowingStream
        //        is deallocated, its `onTermination` fires
        //     -> MLXOpenAIService.streamChatCompletionFrames's inner
        //        task is cancelled, its iteration on the engine stream
        //        exits, the engine stream is deallocated, its
        //        `onTermination` fires
        //     -> MultiModelBatchSchedulerEngine.streamChatCompletion's
        //        `onTermination` cancels the bridge's internal id.
        //
        // The cancellation-registry token below remains so the explicit
        // `if token.isCancelled` check inside the streaming loop also
        // fires on the next iteration (defense in depth — both paths
        // reach the same teardown).
        // Forward the coordinator request-id to the owning EngineV2 bridge so
        // `CBv2Engine.cancel` drops the row promptly (the in-flight step
        // completes, then the engine delivers `.finished(.cancelled)` and
        // the bridge tears down). The zero-slot guard avoids an actor hop.
        // Defense in depth:
        // the primary v2 teardown is the same Task-cancellation propagation
        // documented above (the bridge stream's onTermination cancels the
        // engine-minted id); this fan-out additionally catches any submit
        // made directly under the coordinator id.
        // The profile rides along so the owning bridge can take the
        // `tokens_after_cancel` snapshot at cancel receipt even though the
        // coordinator id misses its `req-…` map (profile-identity match).
        // ORDER: the bridge snapshot runs BEFORE the registry await below.
        // The profile-identity scan is serialized on the bridge actor against
        // `recordFinish`, so a miss means "never submitted" or "already
        // finished" — the latter records `tokens_after_cancel = 0` rather
        // than omitting the field.
        if hasEngineV2Slots {
            let owned = await engineV2Runtime.cancel(requestId: requestId, profile: profile)
            if !owned {
                profile?.recordTokensAfterCancelIfFinished()
            }
        }

        let reason = coordinatorCancelReasons.removeValue(forKey: requestId)
        cancellationRegistry.cancel(
            requestId: requestId, cause: receivedFromCoordinator ? .coordinatorCancel(reason) : localCause)

        // The earlier bridge/registry calls suspend this actor. Read the
        // CURRENT association and retain the CURRENT actual native Task now,
        // before erasing the link retirement uses to find that Task. No await
        // may separate this handoff from association removal below. Keep the
        // original capacity snapshot and Task.cancel ordering unchanged.
        let currentModelID = requestToModel[requestId]
        let isNativeCancellation = currentModelID.map { modelID in
            nativeMiMoLoads[modelID] != nil
                || modelSlots[modelID].flatMap({ Self.nativeMiMoLoad(in: $0.modelContainer) }) != nil
        } ?? false
        if let modelID = currentModelID, let task = inflightTasks[requestId] {
            retainNativeMiMoHostConsumer(task, modelID: modelID)
        }

        if requestToModel.removeValue(forKey: requestId) != nil {
            if !hadInflightTask {
                stats.incrementCancelDuringModelLoad()
            }
            powerAssertion.release()
        }

        // Internal, nil in production. This native-only observation/hold seam
        // cannot replace the handoff, snapshot, registry or Task cancellation.
        // It exposes the actor suspension window after association erasure.
        if isNativeCancellation, let afterNativeCancellationAssociationErasureForTesting {
            await afterNativeCancellationAssociationErasureForTesting()
        }

        syncWarmModelState()
        // Cancel the inflight Task BEFORE scheduling the capacity refresh so
        // cancellation stops generation promptly and the refreshed snapshot
        // reflects the cancelled state rather than sampling running=1 and
        // consuming the heartbeat throttle window while the GPU keeps running.
        // Preserves the native handoff & erasure-hook ordering above.
        if let task = inflightTasks.removeValue(forKey: requestId) {
            task.cancel()
        }
        scheduleAggregateCapacityUpdate()
    }

    /// The connection to the coordinator dropped.
    internal func handleCoordinatorDisconnected() async {
        modelSwitchTask?.cancel()
        if clearAutopilotControl(relaxReserveAsync: false) {
            await relaxAutopilotReserveAfterWithdrawal()
        }
        logger.warning(.coordinatorDisconnected)
        cancelAllWaitingAdmissionControl()
        // A request whose sealed body carries a resume id keeps running, and
        // its output is kept for a matching dispatch from a surviving
        // coordinator (`ProviderLoop+RequestResume.swift`). Every other
        // in-flight request is cancelled at once -- the coordinator will not
        // route responses for a dead connection.
        let disconnectedAt: ContinuousClock.Instant =
            coordinatorDisconnectStamps.isEmpty ? .now : coordinatorDisconnectStamps.removeFirst()
        let held = holdResumableRequests(at: disconnectedAt)
        await cancelAllInflight(cause: .connectionLost, keeping: held)
    }

    /// `cause`: the connection dropped, or this Mac stops (a forced drain or
    /// a shutdown whose drain timed out). `kept`: the held resumable requests
    /// a dropped connection leaves running, with their accounting.
    internal func cancelAllInflight(cause: InferenceEarlyEndCause, keeping kept: Set<String> = []) async {
        let requestIds = inflightTasks.keys.filter { !kept.contains($0) }
        for requestId in requestIds {
            await handleCancellation(requestId: requestId, receivedFromCoordinator: false, localCause: cause)
        }
        // A native task can have registered during one of those actor hops.
        // Retain its exact handle before clearing maps; legacy behavior stays.
        for (requestID, task) in inflightTasks where !kept.contains(requestID) {
            if let modelID = requestToModel[requestID], nativeMiMoLoads[modelID] != nil {
                retainNativeMiMoHostConsumer(task, modelID: modelID)
                task.cancel()
            }
        }
        closeResumableRequests(except: kept)
        inflightTasks = inflightTasks.filter { kept.contains($0.key) }
        completedBeforeTaskRegistration = completedBeforeTaskRegistration.filter { kept.contains($0) }
        inflightProfiles = inflightProfiles.filter { kept.contains($0.key) }
        if kept.isEmpty {
            if !requestToModel.isEmpty {
                powerAssertion.releaseAll()
            }
        } else {
            // Held requests keep their assertions; each other one still
            // mapped gives its own back.
            for requestID in requestToModel.keys
            where !kept.contains(requestID) && !requestID.hasPrefix(Self.engineV2RecoveryPinPrefix) {
                powerAssertion.release()
            }
        }
        // Preserve wedge-recovery pins: they are NOT inflight requests —
        // they keep the idle monitor and the eviction filters off a slot
        // whose engine is mid-rebuild (ProviderLoop+EngineV2Liveness), and
        // the recovery removes its own pin when it finishes. A
        // disconnect-driven mass cancel must not strip that protection.
        // (Pins never hold a power assertion, so releaseAll is unaffected.)
        requestToModel = requestToModel.filter {
            kept.contains($0.key) || $0.key.hasPrefix(Self.engineV2RecoveryPinPrefix)
        }
        syncWarmModelState()
    }

    internal func finishInflightRequest(requestId: String) async {
        resumableRequestFinished(requestId)
        acceptedLifecycleRequests.remove(requestId)
        coordinatorCancelledAt.removeValue(forKey: requestId)
        let completedTask = inflightTasks.removeValue(forKey: requestId)
        let hadRegisteredTask = completedTask != nil
        let modelId = requestToModel.removeValue(forKey: requestId)
        if let completedTask, let modelId {
            retainNativeMiMoHostConsumer(completedTask, modelID: modelId)
        }
        // Dropping the map entry does not disarm the builder's
        // `onTokensAfterCancel` hook: the bridge holds the builder through
        // `ActiveRequestState.profile` until its own finish, and the hook
        // captures only the process-lifetime stats sink (never this map or
        // the loop), so a counter that lands after this removal still adds.
        inflightProfiles.removeValue(forKey: requestId)
        if !hadRegisteredTask, modelId != nil {
            completedBeforeTaskRegistration.insert(requestId)
        }
        if let modelId {
            powerAssertion.release()
            modelSlots[modelId]?.lastInferenceAt = .now
            syncWarmModelState()
        }
        await updateAggregateCapacity()
    }

    /// Whether any inference work is still in flight — coordinator-routed
    /// (`inflightTasks`/`requestToModel`) OR local-endpoint streams
    /// (`localReservations`). Drain logic (shutdown + update hot-swap) waits on
    /// all three so a local stream is never cut off mid-generation.
    internal var hasInflightWork: Bool {
        !acceptedLifecycleRequests.isEmpty || !inflightTasks.isEmpty || !requestToModel.isEmpty || localReservations.hasAny || localResponseTracker.activeCount > 0
    }

    internal func waitForInflightDrain(timeout: Duration, reason: String = "shutdown") async -> Bool {
        guard hasInflightWork || autopilotCommand != nil else { return true }
        logger.info("Waiting up to \(timeout.components.seconds)s for active inference to finish before \(reason)")
        let started = ContinuousClock.now
        while hasInflightWork || autopilotCommand != nil {
            if Task.isCancelled { return false }
            if ContinuousClock.now - started >= timeout {
                return false
            }
            do {
                try await taskSleep( .milliseconds(250))
            } catch {
                return false
            }
        }
        return true
    }

}
