import Foundation
import MLXLMCommon

// Copyright © 2026 Eigen Labs.
//
// Default-off integration of the co-residency memory planner into the model
// load/eviction path. With DARKBLOOM_CORESIDENCY_MM off, evictUntilAvailable
// calls the parent loop unchanged; this file's code never runs.

extension ProviderLoop {
    struct CoResidencyInputs {
        let snapshot: CoResidencyMemoryPlanner.Snapshot
        let residents: [CoResidencyMemoryPlanner.Resident]
        let request: CoResidencyMemoryPlanner.Request
        let configuration: CoResidencyMemoryPlanner.Configuration
    }

    static func coResidencyWeightBytes(fromGb gb: Double) -> UInt64 {
        guard gb.isFinite, gb > 0 else { return 0 }
        let bytes = (gb * CoResidencyMemoryPlanner.bytesPerGiB).rounded(.up)
        guard bytes < Double(UInt64.max) else { return .max }
        return UInt64(bytes)
    }

    static func coResidencySeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1e18
    }

    /// One coherent planner input from the live budget snapshot, resident
    /// slots and recent unload records. Never touches MLX or allocates.
    func coResidencyInputs(
        weightsGb: Double, allowEviction: Bool, targetModelId: String
    ) async -> CoResidencyInputs {
        let now = ContinuousClock.now
        let nowDate = Date()
        let headroom = kvBudget.memoryHeadroomSnapshot()
        let snapshot = CoResidencyMemoryPlanner.Snapshot(
            totalBytes: headroom.totalBytes,
            systemAvailableBytes: headroom.systemAvailableBytes,
            activeBytes: headroom.activeBytes,
            cacheBytes: headroom.cacheBytes,
            reserveBytes: kvBudget.loadReserveBytes,
            activationReserveBytes: resolvedActivationReserveBytes,
            minimumKVBytes: UnifiedMemoryCap.minimumLoadKVBytes,
            outstandingReservationBytes: headroom.unmaterializedCommittedBytes,
            reclaimableHostBytes: UInt64(max(0, kvBudget.memoryOnlyPool.bytesInUse)),
            reclaimableRetainedKVBytes: UInt64(max(0, CBv2RetainedKVSegments.retainedBytes)))
        let exclusions = evictionExclusions()
        var residents: [CoResidencyMemoryPlanner.Resident] = []
        for (modelId, slot) in modelSlots
        where !modelsUnloading.contains(modelId) {
            let grant = await slot.engineV2.resliceAdmissionBytesClaim()
            let floor = await slot.engineV2.minimumServiceableGrantBytes()
            guard modelSlots[modelId] != nil, !modelsUnloading.contains(modelId) else { continue }
            residents.append(
                CoResidencyMemoryPlanner.Resident(
                    modelId: modelId,
                    weightsBytes: UInt64(max(0, slot.sizing.weightsBytes)),
                    kvGrantBytes: UInt64(max(0, grant)),
                    kvFloorBytes: floor > 0 ? UInt64(floor) : 0,
                    loadedAgoSeconds: Self.coResidencySeconds(now - slot.loadedAt),
                    usedAgoSeconds: Self.coResidencySeconds(now - slot.lastInferenceAt),
                    isEvictable: exclusions[modelId] == nil))
        }
        let evictedAgo: Double? = recentUnloads.reversed()
            .first {
                $0.model == targetModelId
                    && $0.cause == ResidencyUnloadCause.memory.rawValue
            }
            .map { max(0, nowDate.timeIntervalSince1970 - $0.at) }
        let request = CoResidencyMemoryPlanner.Request(
            modelId: targetModelId,
            weightsBytes: Self.coResidencyWeightBytes(fromGb: weightsGb),
            allowEviction: allowEviction,
            lastEvictedAgoSeconds: evictedAgo)
        return CoResidencyInputs(
            snapshot: snapshot, residents: residents, request: request,
            configuration: CoResidencyMemoryPlanner.Configuration())
    }

    /// Co-residency variant of evictUntilAvailable: same gates, same
    /// cancellation/retirement pauses, but every eviction is planned by
    /// CoResidencyMemoryPlanner (reclaim pools, preshrink KV, LRU victim,
    /// anti-thrash refusal). Executes one planner action per iteration and
    /// re-samples, so an action that does not free physical bytes cannot cause
    /// a stale plan or an over-eviction.
    internal func evictUntilAvailableWithCoResidency(
        weightsGb: Double, allowEviction: Bool = true,
        waitForQwen4Retirement: Bool = false, targetModelId: String = ""
    ) async throws {
        var didShrink = false
        var releaseAttempted = false
        var shrinkExhausted = false
        var iterations = 0
        do {
            while true {
                iterations += 1
                guard iterations <= 512 else {
                    throw InferenceError.modelLoadFailed(
                        "Insufficient memory for '\(targetModelId)' after bounded co-residency actions")
                }
                try Task.checkCancellation()
                if isShuttingDown { throw CancellationError() }
                let available = await availableMemoryGb(checkingNow: loadMemoryRetirement?.nextDelay() != nil)
                let requiredGb = ModelLoadAdmission.requiredToLoadGb(
                    weightsGb: weightsGb, headroomGb: loadHeadroomGb)
                if available >= requiredGb { return }
                if waitForQwen4Retirement, let retirement = qwen4MemoryRetirement,
                    try await retirement.pauseForRecheck() { continue }
                if let retirement = nemotronSuperMemoryRetirement,
                    try await retirement.pauseForRecheck() { continue }
                if let retirement = loadMemoryRetirement,
                    try await retirement.pauseForRecheck() { continue }
                let inputs = await coResidencyInputs(
                    weightsGb: weightsGb, allowEviction: allowEviction,
                    targetModelId: targetModelId)
                var snapshot = inputs.snapshot
                if releaseAttempted {
                    snapshot = CoResidencyMemoryPlanner.Snapshot(
                        totalBytes: snapshot.totalBytes,
                        systemAvailableBytes: snapshot.systemAvailableBytes,
                        activeBytes: snapshot.activeBytes, cacheBytes: 0,
                        reserveBytes: snapshot.reserveBytes,
                        activationReserveBytes: snapshot.activationReserveBytes,
                        minimumKVBytes: snapshot.minimumKVBytes,
                        outstandingReservationBytes: snapshot.outstandingReservationBytes,
                        reclaimableHostBytes: 0, reclaimableRetainedKVBytes: 0)
                }
                var residents = inputs.residents
                if shrinkExhausted {
                    residents = residents.map { resident in
                        CoResidencyMemoryPlanner.Resident(
                            modelId: resident.modelId,
                            weightsBytes: resident.weightsBytes,
                            kvGrantBytes: resident.kvFloorBytes,
                            kvFloorBytes: resident.kvFloorBytes,
                            loadedAgoSeconds: resident.loadedAgoSeconds,
                            usedAgoSeconds: resident.usedAgoSeconds,
                            isEvictable: resident.isEvictable)
                    }
                }
                let decision = CoResidencyMemoryPlanner.plan(
                    snapshot: snapshot, residents: residents,
                    request: inputs.request, configuration: inputs.configuration)
                switch decision {
                case .admit:
                    return
                case .execute(let actions, _, _, _):
                    guard let first = actions.first else {
                        throw InferenceError.modelLoadFailed(
                            "Insufficient memory for '\(inputs.request.modelId)' at co-residency admission")
                    }
                    switch first {
                    case .releaseReclaimableMemory:
                        if releaseAttempted { continue }
                        releaseAttempted = true
                        await releaseReclaimableMemoryForLoad()
                        continue
                    case .shrinkKV:
                        let shrinks: [(modelId: String, toBytes: UInt64)] = actions.compactMap {
                            action in
                            if case .shrinkKV(let modelId, _, let toBytes) = action {
                                return (modelId, toBytes)
                            }
                            return nil
                        }
                        if await applyCoResidencyKVShrinks(shrinks) {
                            didShrink = true
                        } else {
                            shrinkExhausted = true
                        }
                        continue
                    case .evict(let modelId):
                        guard modelSlots[modelId] != nil,
                            evictableModelSlots()[modelId] != nil,
                            !modelsUnloading.contains(modelId)
                        else { continue }
                        logger.info("Evicting idle model \(modelId) to free memory (co-residency)")
                        if await unloadModel(modelId, forEviction: true) {
                            noteResidencyUnload(modelId, cause: .memory)
                        }
                        continue
                    }
                case .refuse(let refusal, _, _):
                    if didShrink {
                        await resliceGrowSurvivors()
                        didShrink = false
                    }
                    throw InferenceError.modelLoadFailed(
                        coResidencyRefusalMessage(
                            refusal, request: inputs.request, inputs: inputs))
                }
            }
        } catch {
            if didShrink { await resliceGrowSurvivors() }
            throw error
        }
    }

    /// Apply survivor KV shrinks under the re-slice gate. Never increases a
    /// grant and never drops below the slot's serviceability floor. Returns
    /// true when at least one grant changed.
    private func applyCoResidencyKVShrinks(
        _ shrinks: [(modelId: String, toBytes: UInt64)]
    ) async -> Bool {
        guard !shrinks.isEmpty else { return false }
        await acquireResliceGate()
        defer { releaseResliceGate() }
        var changed = false
        for item in shrinks {
            guard let slot = modelSlots[item.modelId],
                !modelsUnloading.contains(item.modelId)
            else { continue }
            let current = await slot.engineV2.resliceAdmissionBytesClaim()
            let floor = await slot.engineV2.minimumServiceableGrantBytes()
            let target: Int = item.toBytes >= UInt64(Int.max) ? Int.max : Int(item.toBytes)
            let clamped = max(min(target, current), min(floor, current))
            if clamped < current {
                await slot.engineV2.updateKVBytesCapacity(clamped)
                let after = await slot.engineV2.resliceAdmissionBytesClaim()
                if after < current { changed = true }
            }
        }
        return changed
    }

    private func coResidencyRefusalMessage(
        _ refusal: CoResidencyMemoryPlanner.Refusal,
        request: CoResidencyMemoryPlanner.Request, inputs: CoResidencyInputs
    ) -> String {
        let available = String(
            format: "%.1f",
            Double(CoResidencyMemoryPlanner.availableBytes(inputs.snapshot))
                / CoResidencyMemoryPlanner.bytesPerGiB)
        let required = String(
            format: "%.1f",
            Double(CoResidencyMemoryPlanner.saturatingAdd(
                inputs.request.weightsBytes,
                CoResidencyMemoryPlanner.saturatingAdd(
                    inputs.snapshot.activationReserveBytes, inputs.snapshot.minimumKVBytes)))
                / CoResidencyMemoryPlanner.bytesPerGiB)
        switch refusal.reason {
        case .evictionDisabled:
            return "Insufficient memory (\(available) GB free, need \(required) GB) "
                + "to load without evicting resident models"
        case .insufficientMemory:
            let evictable = evictableModelSlots()
            if evictable.isEmpty {
                return "Insufficient memory (\(available) GB free, need \(required) GB) "
                    + noEvictionCandidateClause()
            }
            let reclaimable = String(
                format: "%.1f",
                Double(reclaimableMemoryBytes(
                    from: evictable, countingRetainedKVSegments: true))
                    / CoResidencyMemoryPlanner.bytesPerGiB)
            return "Insufficient memory (\(available) GB free, need \(required) GB) even after "
                + "evicting every idle model (\(reclaimable) GB reclaimable) — refusing without evicting"
                + unevictableResidentsSentence()
        case .wouldThrash:
            let victim = refusal.victimModelId ?? "another model"
            let retry = String(format: "%.1f", refusal.retryAfterSeconds ?? 0)
            return "Insufficient memory (\(available) GB free, need \(required) GB): evicting '\(victim)' "
                + "for '\(request.modelId)' within the co-residency anti-thrash window would swap "
                + "models back and forth — refusing without evicting (retry after \(retry)s)"
        }
    }
}
