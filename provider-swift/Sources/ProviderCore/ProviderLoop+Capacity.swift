/// ProviderLoop -- aggregate capacity reporting.
///
/// The periodic capacity-refresh heartbeat driver and `updateAggregateCapacity`,
/// which rolls up per-model scheduler capacity + free-memory headroom for the coordinator.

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
    // MARK: - Capacity Refresh

    static let coalesceTerminalCapacityKey = "DARKBLOOM_COALESCE_TERMINAL_CAPACITY"
    static let coalesceAdmitCapacityKey = "DARKBLOOM_COALESCE_ADMIT_CAPACITY"

    internal func startCapacityRefreshMonitor() {
        capacityRefreshTask?.cancel()
        configurePressureSignals()
        startServiceAllowanceRefreshMonitor()
        startPerformanceRefreshMonitor()
        let heartbeatInterval = max(1, loopConfig.config.coordinator.heartbeatIntervalSecs)
        let pollIntervalNs = UInt64(max(1, heartbeatInterval / 2)) * 1_000_000_000
        let me = self
        capacityRefreshTask = Task {
            // Write once immediately so `status`/`doctor` have a fresh file soon
            // after the daemon starts, before the first poll interval elapses.
            await me.writeDaemonState()
            while !Task.isCancelled {
                // `Task.sleep(nanoseconds:)` — NOT the Duration/Clock
                // overload. Under -O (Swift 6.3, macOS 26) the generic
                // `taskSleep(tolerance:clock:)` inlined into this loop
                // aborted the process ~2 s after startup with the task
                // allocator's "freed pointer was not the last allocation"
                // (swift_task_dealloc LIFO violation) — reproduced 100% in
                // the E2E harness from the v0.7.5 integration head and
                // absent in debug builds. The non-generic nanoseconds
                // overload takes a different codegen path and is stable.
                // See the v0.7.5 integration report; revisit on a toolchain
                // bump.
                try? await Task.sleep(nanoseconds: pollIntervalNs)
                if Task.isCancelled { break }
                // One actor hop per tick: capacity snapshot, wedge
                // self-recovery (ProviderLoop+EngineV2Liveness — the
                // capacity snapshot is where the v2 wedge verdict
                // surfaces and this is what ACTS on a confirmed one),
                // then the diagnostics state file for `status`/`doctor`.
                await me.capacityRefreshTick()
            }
        }
    }

    /// One capacity-monitor tick, isolated on the loop actor.
    internal func capacityRefreshTick() async {
        refreshAutopilotSettings()
        if autopilotControl != nil && !autopilotControlIsValid && autopilotCommand == nil {
            if clearAutopilotControl(relaxReserveAsync: false) {
                await relaxAutopilotReserveAfterWithdrawal()
            }
        }
        // Before the rebuild below, so this tick's snapshot counts its stalls.
        superviseTransitions()
        await retryPendingNativeMiMoRetirements()
        // Proactive trim of the MLX reclaimable buffer pool (DAR-338). Freed
        // KV/activation buffers otherwise sit in MLX's cache up to the cache
        // limit and are never returned to the OS — under sustained serving the
        // pool grows monotonically (each completed request parks its buffers)
        // until macOS memory pressure fires. The legacy engine's liveness
        // watchdog drove this sweep every 2s until the v0.7.5 engine deletion
        // removed it with its host; this tick is that watchdog's documented
        // successor. Non-blocking: only signals the off-actor reclaimer
        // (rate-limited, threshold-gated, and windowed so busy engines keep
        // their pool while headroom is healthy); the GPU sync never runs here.
        if nativeMiMoAllowsReclamation() { kvBudget.proactiveReclaimSweep() }
        sweepAutopilotCachedBuilds()
        rescanAutopilotOperatorDownloads()
        refreshAutopilotDownloadStorage()
        await updateAggregateCapacity()
        await recoverWedgedEngineV2Slots()
        await expireAutopilotBridgePlacements()
        await cleanupAutopilotSupersededModels()
        await refreshModelCalibration()
        await refreshAutopilotInventoryRegistration()
        relistEndedAutopilotExclusions()
        await checkSelectedModelRecoveryIfDue()
        superviseServingAuthorization()
        await refreshRunningRequests()
        await refreshLiveSlotPostures()
        refreshPressureSignal()
        writeDaemonState()
    }

    /// Per-slot KV-backend + MTP posture for the diagnostics state file
    /// (`darkbloom status` / `doctor`). Sampled ONLY on the periodic daemon-state
    /// tick — never on the hot request-admit/completion heartbeat path — because
    /// `mtpStatusSnapshot()` requires a bridge actor hop and `writeDaemonState()`
    /// is synchronous.
    internal func refreshLiveSlotPostures() async {
        guard !isShuttingDown else { return }
        var postures: [DaemonSlotPostureBuilder.LiveSlot] = []
        postures.reserveCapacity(modelSlots.count)
        let snapshots = Array(modelSlots.values)
        for slot in snapshots {
            let bridge = slot.engineV2
            postures.append(bridge.slotPosture(await bridge.mtpStatusSnapshot()))
            guard !isShuttingDown else { return }
        }
        lastLiveSlotPostures = postures
    }

    /// Samples the engines' running requests for the state file, a pair's
    /// slot included (its leader's provider holds the pair's bridge).
    internal func refreshRunningRequests(now: TimeInterval = ProcessInfo.processInfo.systemUptime) async {
        let samples = hasEngineV2Slots ? await engineV2Runtime.runningRequestSamples() : []
        let localSamples = samples.filter { sample in
            localServerTask != nil && requestToModel[sample.id] == nil && !sample.isRemoteConsumer
        }
        runningRequests = runningRequestTracker.update(localSamples, now: now)
    }

    /// Optional post-admit background sampling. Cluster members always wait.
    func refreshAdmittedCapacity() async {
        if coalesceAdmitCapacity && !isClusterMember { scheduleAggregateCapacityUpdate() }
        else { await updateAggregateCapacity() }
    }

    internal func scheduleAggregateCapacityUpdate() {
        guard !isShuttingDown, !state.refusingNewWork else { return }
        coalescedCapacityUpdatePending = true
        guard coalescedCapacityUpdateTask == nil else { return }
        coalescedCapacityUpdateGeneration &+= 1
        let generation = coalescedCapacityUpdateGeneration
        let me = self
        coalescedCapacityUpdateTask = Task {
            await me.drainCoalescedAggregateCapacityUpdates(generation: generation)
        }
    }

    private func drainCoalescedAggregateCapacityUpdates(generation: UInt64) async {
        while coalescedCapacityUpdatePending && !Task.isCancelled && !isShuttingDown && !state.refusingNewWork
            && coalescedCapacityUpdateGeneration == generation
        {
            coalescedCapacityUpdatePending = false
            await updateAggregateCapacity()
        }
        if coalescedCapacityUpdateGeneration == generation {
            coalescedCapacityUpdateTask = nil
        }
    }

    func invalidateCapacityRefreshes() {
        capacitySnapshotTicket &+= 1
        coalescedCapacityUpdateGeneration &+= 1
        coalescedCapacityUpdateTask?.cancel()
        coalescedCapacityUpdateTask = nil
        coalescedCapacityUpdatePending = false
        trailingHeartbeatTask?.cancel()
        trailingHeartbeatTask = nil
        capacityHeartbeatThrottle.cancelPendingTrailing()
    }

    func ownsCapacitySnapshot(_ ticket: UInt64) -> Bool {
        ticket == capacitySnapshotTicket && !isShuttingDown
    }

    /// Publish the loaded slots' prefix-cache capabilities, statuses and
    /// memory-tier evidence to the coordinator state. Solo capacity passes
    /// every advertised slot; a cluster member passes its pair slot only.
    func publishPrefixCacheSnapshot(_ loadedSlots: [(String, EngineV2Bridge)]) {
        state.setPrefixCacheSnapshot(
            sources: Dictionary(uniqueKeysWithValues: loadedSlots.compactMap { modelId, bridge in
                bridge.durablePrefixCacheEvidenceSource.map { (modelId, $0) }
            }),
            memorySources: Dictionary(uniqueKeysWithValues: loadedSlots.compactMap { modelId, bridge in
                bridge.residentPrefixCacheEvidence.map { (modelId, $0) }
            }),
            statuses: loadedSlots.map { _, bridge in bridge.prefixCacheModelStatus() },
            runtimeIdentityAvailable: binaryHash?.isEmpty == false)
    }

    /// Publishes prefix-cache snapshots for all advertised, non-unloading
    /// resident slots. Filtering out `modelsUnloading` before `bridge.shutdown()`
    /// prevents clean unloads from emitting false `.error / .cacheInitFailed /
    /// .cacheClosed` statuses in concurrent heartbeats.
    func publishLoadedPrefixCacheSnapshot() {
        let loadedSlots = modelSlots.compactMap { modelId, slot
            -> (String, EngineV2Bridge)? in
            guard advertisedModels[modelId] != nil, !modelsUnloading.contains(modelId) else { return nil }
            return (modelId, slot.engineV2)
        }
        publishPrefixCacheSnapshot(loadedSlots)
    }

    /// `attempt`: internal retry counter for the stale-snapshot guard below;
    /// callers use the default.
    internal func updateAggregateCapacity(attempt: Int = 0) async {
        // A member's capacity is its pair slot or nothing; it samples no
        // local memory (the pair's memory is on its owners).
        if isClusterMember { await refreshClusterPairCapacity(); return }
        guard !isShuttingDown else { return }
        capacitySnapshotTicket &+= 1
        let ticket = capacitySnapshotTicket
        if let rebuild = capacityRebuildForTesting {
            await rebuild()
            if ownsCapacitySnapshot(ticket) { capacityPublishedTicketForTesting = ticket }
            return
        }
        // Reserve epoch at entry: the hops below (engine summary, KV
        // outstanding) are actor suspensions, and a reserve push landing
        // across them (a verified prefetch raising the floor, a retirement
        // relaxing it, a load's own marker transitions) would leave this
        // invocation publishing pre-push figures. Not every push site
        // publishes a replacement, so a tripped guard RECOMPUTES rather
        // than returns. For activation-reserve epochs the third attempt
        // may publish one epoch behind rather than wait until the next tick.
        // Staging and model-drain changes invalidate the old snapshot; their mutation
        // paths explicitly publish a replacement.
        let autopilotGenerationAtEntry = autopilotGeneration
        let reserveEpochAtEntry = activationReserveEpoch
        let stagingGenerationAtEntry = mtpStagingReservations.generation
        let drainGenerationAtEntry = mtpAdmissionDrains.generation
        // ONE ENGINE (v0.7.5): `EngineV2Runtime.capacitySummary` is the ONLY
        // slot source — every loaded model serves through a v2 bridge; the
        // legacy scheduler fold is gone. Same `BackendSlotCapacity` wire
        // shape, same slot-state strings ("idle"/"running"/"crashed").
        var allSlots: [BackendSlotCapacity] = []
        var totalActive = 0
        if hasEngineV2Slots {
            // Fleet context for the v2 budget clamp: engine grants are now
            // RE-SLICED at load/unload, so between re-slices this clamp is a
            // near-inert safety net — but it stays: it recomputes each
            // bridge's live budget from CURRENT fleet residency (weights of
            // ALL slots, including mid-unload ones whose bytes are still
            // resident) so the reported max can never advertise capacity the
            // shared KV gate would reject. The runtime reads each engine's
            // CURRENT (post-re-slice) grant per heartbeat — never a stale
            // construction-time figure. Heartbeat cadence only.
            var totalResidentWeightBytes = mtpStagingBytes
            for (_, slot) in modelSlots {
                let (sum, overflow) = totalResidentWeightBytes
                    .addingReportingOverflow(UInt64(max(0, slot.sizing.weightsBytes)))
                totalResidentWeightBytes = overflow ? .max : sum
            }
            for (modelID, sizing) in nativeMiMoRetiringSizing where modelSlots[modelID] == nil {
                let (sum, overflow) = totalResidentWeightBytes.addingReportingOverflow(UInt64(max(0, sizing.weightsBytes)))
                totalResidentWeightBytes = overflow ? .max : sum
            }
            // Super owners' lanes, decode rows and rounds sit beside their
            // grants in the same ledger: resident, never KV room.
            let (withSuperReservations, reservationOverflow) = totalResidentWeightBytes
                .addingReportingOverflow(nemotronSuperReservedBesideGrantBytes())
            totalResidentWeightBytes = reservationOverflow ? .max : withSuperReservations
            // Physical memory MUST come from the same source the re-slice
            // grant arithmetic uses (`fleetKVBudgetBytes`): the test hooks'
            // override when installed, the machine's real memory otherwise.
            // Mixing sources makes the clamp bind spuriously on any box
            // smaller than the hooked figure (grants computed against the
            // override, clamp against real RAM) — nil hooks ⇒ production
            // behavior unchanged.
            let engineV2 = await engineV2Runtime.capacitySummary(
                fleetKV: EngineV2Runtime.FleetKVContext(
                    totalResidentWeightBytes: GLM5NextLoadFaultState.addingRetainedResidentBytes(
                        to: totalResidentWeightBytes),
                    activationReserveBytes: resolvedActivationReserveBytes,
                    configReserveBytes: Self.memoryReserveBytes(
                        forGiB: loopConfig.config.provider.memoryReserveGB),
                    physicalBytes: engineV2SlotHooks?.physicalMemoryBytes
                        ?? ProcessInfo.processInfo.physicalMemory))
            guard ownsCapacitySnapshot(ticket) else { return }
            allSlots.append(contentsOf: engineV2.slots)
            totalActive += engineV2.activeRequests
        }

        let gbDivisor = 1024.0 * 1024.0 * 1024.0
        let processMemory = kvBudget.memoryHeadroomSnapshot()
        let totalMem = processMemory.totalBytes

        // Max model weight we could load right now (single source of truth for
        // the coordinator's cold-load routing). Holds back the same load reserve
        // the load gate uses, so it enforces the 90% cap.
        //
        // Eviction handling: current MLX usage may be reclaimed by evicting idle
        // models on a cold load, only without serving work or retained MTP targets. MLX
        // memory is global (it also covers the local inference endpoint, whose
        // streams are tracked by localReservations, not modelSlots), so a model
        // serving a local request is NOT evictable. `hasInflightWork` is the
        // comprehensive signal (coordinator inflight + local streams): when work
        // is in flight we treat NOTHING as reclaimable (conservative, never
        // advertises an actively-served model's weights as free). Retained MTP
        // targets also prevent reclaim credit, even when all slots are idle.
        let mlxActiveBytes = processMemory.activeBytes
        let mlxPeakBytes = UInt64(max(0, MLX.GPU.peakMemory))
        let mlxCacheBytes = processMemory.cacheBytes
        let (sumUsed, usedOverflow) = mlxActiveBytes.addingReportingOverflow(mlxCacheBytes)
        let mlxUsed = usedOverflow ? UInt64.max : sumUsed
        // Held Autopilot placements are never evicted for a cold load, so
        // their resident weights are no reclaim credit.
        let reclaimableMlx: UInt64 = hasInflightWork || mtpStagingReservations.hasRetainedTargets
            || !nativeMiMoAllowsReclamation() ? 0 : mlxUsed - min(mlxUsed, autopilotHeldWeightBytes())
        let loadReserve = kvBudget.loadReserveBytes
        // The same sample contains usage and only unmaterialized commitments;
        // loaded native backing is already included in active/cache above.
        // Checkpoints waiting in memory leave before a load needs their room.
        let unmaterializedCommitments = processMemory.loadCommittedBytes
        let freeForLoadGb = nativeMiMoAllowsReclamation() ? ModelLoadAdmission.maxLoadableWeightGb(
            totalBytes: totalMem,
            systemAvailableBytes: processMemory.systemAvailableBytes,
            mlxUsedBytes: reclaimableMlx,
            reserveBytes: loadReserve,
            // The serving set's resolved headroom (measured per-model floors),
            // not the flat default — free_for_load_gb must mirror the load
            // gate this box actually applies (ensureModelLoaded), or the
            // coordinator's cold-load routing desyncs from it.
            headroomGb: loadHeadroomGb,
            outstandingReservationBytes: unmaterializedCommitments) : 0
        let loadUsableGb = ModelLoadAdmission.freeForLoadGb(
            totalBytes: totalMem,
            systemAvailableBytes: processMemory.systemAvailableBytes,
            gpuActiveBytes: mlxActiveBytes,
            gpuCacheBytes: mlxCacheBytes,
            reserveBytes: loadReserve,
            outstandingReservationBytes: unmaterializedCommitments)
        // Same coherent process sample and reserve as load admission, without
        // credit for any resident model. This is weight-only headroom.
        let freeForLoadNoEvictGb = max(0, ModelLoadAdmission.freeForLoadGb(
            totalBytes: totalMem, systemAvailableBytes: processMemory.systemAvailableBytes,
            gpuActiveBytes: mlxActiveBytes, gpuCacheBytes: mlxCacheBytes,
            reserveBytes: loadReserve, outstandingReservationBytes: unmaterializedCommitments)
            - loadHeadroomGb)
        let reclaimer = kvBudget.cacheReclaimerTelemetrySnapshot()
        let reclaimerTelemetry = MLXCacheReclaimerTelemetry(
            cacheLimitBytes: UInt64(max(
                0, MLXMemoryGuard.configuredLimitsSnapshot()?.cacheLimitBytes ?? 0)),
            sweepSignals: reclaimer.sweepSignals,
            reclaims: reclaimer.reclaims,
            reclaimedBytes: reclaimer.reclaimedBytes,
            lastReclaimedBytes: reclaimer.lastReclaimedBytes,
            lastReclaimDurationMs: reclaimer.lastReclaimDurationMs)

        // Stale-snapshot guard (see the epoch capture at entry): the reserve
        // moved while this invocation was suspended — slot budgets and
        // free_for_load_gb here predate the floor the KV gate already
        // enforces. Recompute over the current state instead of publishing
        // them; bounded so a push storm cannot starve the publish.
        // A newer staging/drain refresh owns the replacement snapshot. Never let
        // the bounded reserve retry publish obsolete staging, admission or
        // command-terminal state. An old refresh must not pair pre-command
        // engine slots with a new terminal command acknowledgement.
        if (autopilotGeneration != autopilotGenerationAtEntry
            || mtpStagingReservations.generation != stagingGenerationAtEntry
            || mtpAdmissionDrains.generation != drainGenerationAtEntry) && attempt >= 2 { return }
        guard (autopilotGeneration == autopilotGenerationAtEntry
            && activationReserveEpoch == reserveEpochAtEntry
            && mtpStagingReservations.generation == stagingGenerationAtEntry
            && mtpAdmissionDrains.generation == drainGenerationAtEntry) || attempt >= 2 else {
            logger.info(
                "Capacity snapshot recomputed: activation reserve, MTP staging or admission drain moved during refresh (attempt \(attempt + 1))")
            return await updateAggregateCapacity(attempt: attempt + 1)
        }

        // Profiler process posture (slice 2). ALWAYS attached — the object's
        // presence is the coordinator's "new provider" sentinel. Probe the
        // kernel first so a recovered warning/critical level is not reported
        // as sticky (the DispatchSource has no `.normal` event).
        _ = refreshMemoryPressureLevel()
        let pressureLevel: MemoryPressureLevelWire
        switch lastMemoryPressureLevel.value {
        case .normal: pressureLevel = .normal
        case .warning: pressureLevel = .warning
        case .critical: pressureLevel = .critical
        }
        let capacityTelemetry = CapacityTelemetry(
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            memoryPressureLevel: pressureLevel,
            mlxNumResources: Int64(max(0, MLX.Memory.numResources)),
            inAdmission: Int64(requestToModel.count),
            inflightTasks: Int64(inflightTasks.count),
            processMemory: processMemoryTelemetrySampler.capture(processMemory))

        // Existing coordinators reject reloading per model; an unknown new
        // state would remain routable. Keep other slots and provider status live.
        for index in allSlots.indices where autopilotCommand != nil || mtpAdmissionDrains.contains(allSlots[index].model) {
            allSlots[index].state = "reloading"
        }
        let nativeMiMoFaultRetained = nativeMiMoRegistry.hasRetainedFault
            || MiMoV26NativeLoadRegistry.shared.hasRetainedFault
        let nativeColdAdmissionBlocked = !nativeMiMoAllowsReclamation()
        for index in allSlots.indices {
            if nativeMiMoFaultRetained && hasNativeMiMoOwner(allSlots[index].model) {
                allSlots[index].state = "crashed"
            } else if nativeMiMoPendingRetirements[allSlots[index].model] != nil
                || nativeMiMoRetiring.contains(allSlots[index].model) {
                allSlots[index].state = "reloading"
            }
        }
        // Work totals and exact reservation IDs must describe one ledger
        // epoch. Independent per-slot actor snapshots can otherwise pair old
        // work with a new owner having the same service fraction.
        let serviceSnapshot = kvBudget.serviceBudget.capacitySnapshot(slots: allSlots)
        for index in allSlots.indices {
            allSlots[index].deadlineWork = serviceSnapshot.deadlineWorkByModel[allSlots[index].model]
        }
        let capacity = BackendCapacity(
            slots: allSlots,
            wholeMacServiceUsed: serviceSnapshot.usedFraction,
            wholeMacServiceRetirementProtocol: 1,
            wholeMacServiceReservations: serviceSnapshot.reservations,
            gpuMemoryActiveGb: Double(mlxActiveBytes) / gbDivisor,
            gpuMemoryPeakGb: Double(mlxPeakBytes) / gbDivisor,
            gpuMemoryCacheGb: Double(mlxCacheBytes) / gbDivisor,
            totalMemoryGb: Double(totalMem) / gbDivisor,
            // Existing resident peers stay serviceable, but the coordinator
            // must not see cold-load credit that local admission will refuse.
            freeForLoadGb: nativeColdAdmissionBlocked ? 0 : freeForLoadGb,
            loadUsableGb: nativeColdAdmissionBlocked ? 0 : loadUsableGb,
            loadHeadroomGb: loadHeadroomGb,
            loadTransitionActive: isLoadingAny || !modelsLoading.isEmpty
                || !modelsUnloading.isEmpty
                || autopilotCommand != nil
                || !startupPreloadPendingModels.isEmpty
                || mtpStagingReservations.hasRetainedTargets,
            mlxCacheReclaimer: reclaimerTelemetry,
            telemetry: capacityTelemetry,
            prefixCacheMaintenance: PrefixCacheMaintenanceTelemetry(SSDWholeRootMaintainer.shared.statsSnapshot())
        )
        autopilotFreeNoEvictGb = nativeColdAdmissionBlocked ? 0 : freeForLoadNoEvictGb
        publishModelAutopilotSnapshot()
        state.setModelAutopilotCapacity(capacity, snapshot: state.modelAutopilot)
        state.inferenceActive = totalActive > 0
        publishLoadedPrefixCacheSnapshot()

        // Routing v2, Phase 1: every capacity rebuild flows through here —
        // request admitted (post-submit refresh), completed/cancelled, model
        // loaded/unloaded/evicted, wedge recovery flipping a slot to
        // "crashed"/"reloading", and the periodic tick that picks up token
        // budget drift. Comparing the fresh payload against the last SENT
        // heartbeat's payload (the published snapshot) is therefore the one
        // seam that implements all of the plan's event triggers without
        // forking any of those call sites.
        //
        // Diagnostics-only `mtpStatusSnapshot()` posture sampling lives in
        // `refreshLiveSlotPostures()` on the periodic daemon-state tick so hot
        // admit/finish/cancel heartbeats pay zero extra bridge actor hops.
        scheduleEventHeartbeatIfMaterial()
    }

    /// Fire (or schedule) an out-of-band heartbeat when the freshly rebuilt
    /// capacity materially differs from the last one the coordinator saw.
    /// Steady-state updates are rate-capped at `CapacityHeartbeatThrottle.minInterval`
    /// with trailing-edge coalescing; urgent availability edges (`running -> idle`,
    /// slot freed, recovery from `reloading`/`crashed`, or `loadTransitionActive`
    /// dropping `true -> false`) bypass the throttle immediately at 0 ms and
    /// cancel any pending trailing timer. The 5s baseline heartbeat keeps
    /// running untouched as liveness.
    internal func scheduleEventHeartbeatIfMaterial() {
        guard let capacity = state.backendCapacity else { return }
        let previous = state.publishedCapacity
        guard CapacityHeartbeatMateriality.isMaterial(
            previous: previous, current: capacity)
        else { return }
        let urgent = CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(
            previous: previous, current: capacity)
        switch capacityHeartbeatThrottle.noteMaterialChange(now: .now, urgent: urgent) {
        case .sendNow:
            if urgent {
                trailingHeartbeatTask?.cancel()
                trailingHeartbeatTask = nil
            }
            guard let client = coordinatorClient else { return }
            Task { await client.sendEventHeartbeat() }
        case .scheduled(let after):
            let me = self
            let generation = capacityHeartbeatThrottle.trailingGeneration
            // `Task.sleep(nanoseconds:)`, NOT the Duration/Clock overload —
            // same -O task-allocator crash documented on the capacity poll
            // loop above.
            let delayNs = UInt64(max(0, after.components.seconds)) * 1_000_000_000
                + UInt64(max(0, after.components.attoseconds / 1_000_000_000))
            trailingHeartbeatTask = Task {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled { return }
                await me.fireTrailingEventHeartbeat(generation: generation)
            }
        case .coalesced:
            break
        }
    }

    /// Trailing-edge send: services the one scheduled verdict matching
    /// `generation`. Checking `generation` first prevents a stale cancelled
    /// timer that already passed `Task.isCancelled` from clobbering a newer
    /// `trailingHeartbeatTask` or consuming its send early. Deliberately does
    /// NOT rebuild capacity first — `state.backendCapacity` already holds the
    /// latest rebuild (that rebuild is what coalesced into this timer), and
    /// rebuilding here would re-enter the materiality check.
    internal func fireTrailingEventHeartbeat(generation: UInt64) async {
        guard generation == capacityHeartbeatThrottle.trailingGeneration else { return }
        trailingHeartbeatTask = nil
        guard !isShuttingDown,
            capacityHeartbeatThrottle.takeScheduledSend(now: .now, generation: generation)
        else { return }
        await coordinatorClient?.sendEventHeartbeat()
    }

}
