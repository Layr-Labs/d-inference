// Copyright © 2026 Eigen Labs.
//
// Heartbeat capacity + engine-health signals for the v2 bridge:
//
//   * `backendSlotCapacity()` maps the engine's `CBv2CapacitySnapshot`
//     into the EXISTING `BackendSlotCapacity` protocol fields — no wire
//     changes, coordinator compatibility preserved. `active_tokens` is the
//     engine's real KV-resident token count (engine truth); the BUDGET
//     fields carry the same committed/worst-case semantics the legacy
//     scheduler reports, because that is the contract the coordinator's
//     admission gate assumes — see the field-mapping table inside
//     `backendSlotCapacity()`.
//
//   * `engine_v2.step_wedge`: the same `WedgeMonitor` primitive the legacy
//     engine uses (admits vs first tokens vs loop progress), with loop
//     progress sampled from the engine's own monotonic
//     `CBv2CapacitySnapshot.stepsExecuted` counter (published every step —
//     the direct analogue of `EngineCore.stepsExecuted`), emitted through
//     the existing `engine_health` telemetry plumbing with
//     `backend=engine_v2` on a wedge-suspected TRANSITION edge (both
//     directions).

import Foundation
import MLX
import MLXLMCommon

extension EngineV2Bridge {

    /// One heartbeat slot for this bridge's model, shaped exactly like the
    /// legacy scheduler's slot (same protocol fields, same state strings)
    /// so the coordinator's admission/routing math is engine-agnostic.
    ///
    /// `kvBytesBudgetClamp` (round-3 PR#499 P2): the engine's admission
    /// ceiling is construction-fixed, so when ANOTHER model loads later the
    /// snapshot's `kvBytesCapacity` goes stale against fleet reality. The
    /// heartbeat caller (`EngineV2Runtime.capacitySummary`) recomputes this
    /// bridge's CURRENT byte budget from live fleet residency
    /// (`EngineV2KVSizing.liveEngineKVBytesBudget`) and passes it here; the
    /// REPORTED `activeTokenBudgetMax` is clamped to it so the coordinator
    /// stops routing requests the shared KV gate would reject. nil ⇒ no
    /// clamp (unit tests / callers without fleet context).
    public func backendSlotCapacity(
        now: ContinuousClock.Instant = .now,
        kvBytesBudgetClamp: Int? = nil
    ) -> BackendSlotCapacity {
        let snapshot = capacitySnapshot()

        // Sample loop progress into the wedge monitor on the heartbeat
        // cadence (mirrors `sampleEngineSteps`), then emit the step_wedge
        // transition signal if the verdict flipped. `stepsExecuted` is the
        // engine's own monotonic step counter — a stalled engine stops
        // incrementing it, which is exactly the flatline term
        // `wedgeSuspected` requires.
        wedgeMonitor.sampleSteps(snapshot.stepsExecuted, now: now)
        wedgeMonitor.sampleQueue(waiting: snapshot.waitingRequests, running: snapshot.activeRequests,
            steps: snapshot.stepsExecuted, now: now)
        emitStepWedgeTransitionIfNeeded(now: now)
        emitAnsweredUnretiredTransitionIfNeeded(now: now)

        // The target auxiliary buffers the engine's admission charges beside
        // the bridge's own price (`TruthfulAuxBudget`; `.zero` off or for a
        // model without any): every token figure below is priced at both.
        let auxiliary = heartbeatAuxiliaryCharge
        let (pricedBytesPerToken, priceOverflow) = kvBytesPerToken.addingReportingOverflow(
            kvBytesPerToken > 0 ? auxiliary.bytesPerToken : 0)
        let tokenPrice = priceOverflow ? 0 : pricedBytesPerToken

        // Worst-case potential is bridge bookkeeping (the snapshot has no
        // per-request max-token view); active tokens are engine truth.
        var maxTokensPotential: Int64 = 0
        var committedBytes = 0
        var committedBytesOverflow = false
        for state in active.values {
            let (tokens, tokenOverflow) = state.promptTokens.addingReportingOverflow(
                state.maxTokens)
            if tokenOverflow {
                maxTokensPotential = Int64.max
                committedBytesOverflow = true
                continue
            }
            let (nextPotential, potentialOverflow) = maxTokensPotential.addingReportingOverflow(
                Int64(tokens))
            maxTokensPotential = potentialOverflow ? Int64.max : nextPotential
            if let reserved = requestReservationBytes(tokenCount: tokens),
               let held = auxiliary.bytes(forTokens: tokens),
               case let (bytes, false) = reserved.addingReportingOverflow(held) {
                let (next, overflow) = committedBytes.addingReportingOverflow(bytes)
                committedBytes = next
                committedBytesOverflow = committedBytesOverflow || overflow
            } else {
                committedBytesOverflow = true
            }
        }

        // Budget fields — SEMANTICS ALIGNED WITH THE LEGACY SCHEDULER
        // (round-2 PR#499 P2). The coordinator's token-budget admission gate
        // is (coordinator/registry/scheduler.go):
        //
        //     activeTokenBudgetUsed + queuedTokenBudget + requestTokens
        //         <= activeTokenBudgetMax        (only when budgetMax > 0)
        //
        // and it expects `used` to carry the COMMITTED worst-case reservation
        // of every accepted request — the legacy scheduler reports
        // Σ(promptTokens + maxTokens) over active bridges
        // (`BatchScheduler.activeTokenBudgetUsed`). Reporting the engine's
        // MATERIALIZED KV here instead (a long-max_tokens request that has
        // only prefilled a small prefix) leaves the remaining growth of
        // accepted requests unprotected: the gate does not consult
        // `max_tokens_potential`, so the coordinator over-routes until the
        // engine starts rejecting post-acceptance. Field mapping (existing
        // wire fields only — no protocol change):
        //
        //   activeTokens          ← snapshot.activeTokens (ENGINE TRUTH: the
        //                           real KV-resident token count)
        //   maxTokensPotential    ← Σ(prompt + maxTokens)  (worst case)
        //   activeTokenBudgetUsed ← ceil(byte-exact active commitments /
        //                           resolved native rate), including recurrent
        //                           and assistant allocation overhead
        //   activeTokenBudgetMax  ← (min(kvBytesCapacity, live fleet clamp) −
        //                           worst-case fixed/block overhead for every
        //                           still-available concurrency slot) / rate
        //                           (0 when the rate or arithmetic is unknown)
        //   queuedTokenBudget     ← 0 (engine-WAITING requests are already
        //                           inside the committed sum above — the
        //                           bridge does not split running/waiting)
        // Coordinator requests are expressed in ordinary tokens. Convert the
        // provider's byte-exact commitments back through the advertised rate;
        // rounding up preserves fixed recurrent and assistant allocation blocks.
        committedBytes = Self.heartbeatCommittedBytes(
            heldBytes: committedBytes, engineReservedBytes: snapshot.kvBytesReserved,
            tracksNativeShutdown: tracksNativeShutdown,
            glm5NextHeldBytes: glm5NextNativeOwner == nil ? nil : glm5NextCommittedBytes())
        committedBytesOverflow = committedBytesOverflow || committedBytes == Int.max
        let budgetUsed: Int64
        if tokenPrice > 0 {
            let (roundedBytes, roundingOverflow) = committedBytes.addingReportingOverflow(
                tokenPrice - 1)
            budgetUsed = committedBytesOverflow || roundingOverflow
                ? Int64.max
                : Int64(roundedBytes / tokenPrice)
        } else {
            budgetUsed = maxTokensPotential
        }
        // Both ceilings resize for segmented and contiguous storage. Their
        // minimum also protects explicit fixed-reference pools, whose backend
        // capacity cannot grow. Zero means an unreported backend ceiling.
        var boundedKVBytesCapacity = snapshot.kvBytesCapacity
        if snapshot.kvBytesBackendCapacity > 0 {
            boundedKVBytesCapacity = min(
                boundedKVBytesCapacity, snapshot.kvBytesBackendCapacity)
        }
        var reportedKVBytesCapacity: Int
        if let kvBytesBudgetClamp {
            reportedKVBytesCapacity = min(boundedKVBytesCapacity, max(0, kvBytesBudgetClamp))
        } else {
            reportedKVBytesCapacity = boundedKVBytesCapacity
        }
        if usesMemoryLimitedConcurrency {
            reportedKVBytesCapacity = min(reportedKVBytesCapacity, admissionCapacityBytes())
        }
        // Below the minimum KV grant an EngineV2 slot advertises no width,
        // so the heartbeat's width and token budget (below) are both 0.
        let servingConcurrency = grantBelowMinimumKV() ? 0 : memoryLimitedConcurrency(
            configured: effectiveServingConcurrency, capacityBytes: reportedKVBytesCapacity)
        let prospectiveRequests = max(0, servingConcurrency - active.count)
        // Each prospective request's fixed state and allocation slack, and
        // the next request's target auxiliary slack (once: an accepted
        // request's is in `budgetUsed`).
        let budgetMax = Self.heartbeatTokenBudgetMax(
            capacityBytes: reportedKVBytesCapacity, prospectiveRequests: prospectiveRequests,
            requestOverheadBytes: maximumRequestOverheadBytes(),
            nextRequestSlackBytes: auxiliary.slackBytes, bytesPerToken: tokenPrice,
            servingConcurrency: servingConcurrency)

        // Profiler slot telemetry (slice 2). ALWAYS attached: the object's
        // presence is the coordinator's "new provider" sentinel. Everything
        // here is bridge/engine bookkeeping already on hand — no new eval,
        // no new actor hop (`mtpStatusSnapshot` is a synchronous read).
        let mtp = mtpStatusSnapshot()
        var partialPrefillRows: Int64 = 0
        for requestState in active.values where requestState.firstTokenAt == nil {
            partialPrefillRows += 1
        }
        // Process-global in-flight blocking eval (MLX `EvalProbe`) — also
        // populates the pre-existing `eval_in_flight_ms` slot field that the
        // v2 bridge never filled.
        let evalInFlightMs = EvalProbe.currentEvalElapsedMs
        let slotTelemetry = SlotTelemetry(
            queuedPrefillTokens: Int64(queuedPrefillTokens),
            partialPrefillRows: partialPrefillRows,
            prefillTokensTotal: prefillTokensTotal,
            prefillRequestsTotal: prefillRequestsTotal,
            generatedTokensTotal: generatedTokensTotal,
            generationRequestsTotal: generationRequestsTotal,
            isolatedPrefillTps: isolatedPrefillEwmaInitialized ? isolatedPrefillTpsEwma : 0,
            ewmaInitialized: isolatedPrefillEwmaInitialized,
            pumpTasks: Int64(pumpTasks.count),
            mtpRoundsTotal: Int64(mtp.rounds),
            mtpProposedTotal: Int64(mtp.proposedTokens),
            mtpAcceptedTotal: Int64(mtp.acceptedDraftTokens),
            kvBytesInUse: Int64(snapshot.kvBytesInUse),
            kvBytesCapacity: Int64(boundedKVBytesCapacity),
            evalInFlightMs: evalInFlightMs,
            stepWallNsTotal: Int64(clamping: snapshot.stepWallNanosTotal),
            decodeRowsTotal: Int64(clamping: snapshot.decodeRowsTotal))

        let state: String
        if recoveryReloading {
            // Recovery self-restart in flight (`EngineV2Bridge+Liveness`):
            // report "reloading" for the whole drain→rebuild window — the
            // legacy `heartbeatSlotState` precedence — so the coordinator
            // deroutes the model without treating it as crashed-forever.
            state = "reloading"
        } else if engineStopped(queueStalledFor: WedgeMonitor.suspectQueueStallSeconds, now: now)
            || (ownedEngine as? CBv2NativeBlockEngine)?.isHealthy == false
            || wedgeMonitor.marksCrashed(
                now: now, engineReportsSteps: !(ownedEngine is DistributedCBv2Engine),
                isActive: { active[$0] != nil })
            || serviceBudget?.idleCalibration.isOverdue(modelCalibration.task) == true {
            // Same truthful-derouting contract as the legacy heartbeat: a
            // wedged slot must not keep advertising healthy. Neither may one
            // whose calibration probe outlived a request's retirement wait:
            // every request would wait for it, then be refused.
            state = "crashed"
        } else {
            state = snapshot.activeRequests > 0 ? "running" : "idle"
        }

        // A stale stacked rate is not this idle Mac's speed (`DecodeRateIdleAge`).
        let observedDecodeTps = DecodeRateIdleAge.published(ewma: publishedDecodeTps,
            newestSampleAge: performanceMeasurements.observationAge("decode", now: now),
            idle: snapshot.activeRequests == 0 && snapshot.waitingRequests == 0,
            maximum: DecodeRateIdleAge.effectiveMaximum)
        return BackendSlotCapacity(
            model: modelId,
            state: state,
            numRunning: UInt32(clamping: max(0, snapshot.activeRequests)),
            numWaiting: UInt32(clamping: max(0, snapshot.waitingRequests)),
            activeTokens: Int64(snapshot.activeTokens),
            maxTokensPotential: maxTokensPotential,
            // Qwen4's network ceiling caps what the coordinator is told; local use is never capped (`Qwen4NetworkPolicy`).
            maxConcurrency: UInt32(clamping: qwen4NetworkCeiling.map {
                Qwen4NetworkPolicy.qwen4MaxConcurrency(servingConcurrency, modelId: modelId, ceiling: $0)
            } ?? servingConcurrency),
            observedDecodeTps: observedDecodeTps,
            observedDecodeTpsAgeMs: DecodeRateIdleAge.publishedAgeMilliseconds(
                rate: observedDecodeTps, movedAt: publishedDecodeAt, now: now),
            // Engine-measured cold-prefill EWMA published as soon as prompt
            // computation completes. Explicit metadata carries age and count.
            observedPrefillTps: observedPrefillTpsEwma,
            activeTokenBudgetUsed: budgetUsed,
            activeTokenBudgetMax: budgetMax,
            queuedTokenBudget: 0,
            kvBytesPerToken: Int64(tokenPrice),
            // Slot-level bookkeeping (recorded by ensureModelLoaded on
            // load completion) — previously the legacy scheduler's field.
            modelLoadTimeMs: modelLoadTimeMs,
            performanceProfile: currentPerformanceProfile.map { .init(
                id: $0.id, runtimeRevision: $0.runtimeRevision,
                contextTokens: advertisedContextTokens ?? $0.contextTokensMax, mtp: $0.mtp) },
            deadlineProfile: currentDeadlineProfile.map { .init(profile: $0) },
            promptWorkIdentity: promptWorkIdentity,
            performanceMeasurements: performanceMeasurementSnapshot(now: now),
            // A resolved profile retains work evidence through temporary
            // posture withdrawal. Unprofiled slots need no timing-only wire
            // changes unless aggregate capacity includes a profiled peer.
            deadlineWork: deadlineProfile == nil ? nil
                : serviceBudget?.deadlineWork(modelID: modelId, epoch: performanceMeasurements.epoch),
            // A cluster's slot says which request sizes the cluster serves, so
            // the coordinator sends it none that it would refuse.
            requestLimits: (ownedEngine as? DistributedCBv2Engine)?.requestLimits(),
            // Per-slot KV-backend discriminator. This is the RESOLVED kind
            // the engine was built with (post-veto, post-fallback), not the
            // operator's request, and it is reported on EVERY heartbeat —
            // unlike the once-per-construction `engine_v2_kv_backend`
            // telemetry event, which rides a droppable best-effort sink and
            // is therefore not a fleet inventory.
            kvBackend: kvBackendKind.rawValue,
            // …and WHY it is that kind, when the kind is not what was
            // asked for. Without this the two populations the v0.8.0
            // rollout must separate — contiguous-by-choice and
            // paged-that-fell-back — are the same value on the wire. With
            // `.auto` resolving paged, the common case is a box that could
            // not build paged and degraded (kernel preflight, physical
            // capacity, ineligibility, pool construction); the deliberate
            // case is the `DARKBLOOM_CBV2_PAGED_KV` kill switch. Nothing
            // else on the wire separates them.
            // nil ⇒ no degrade (see `BackendSlotCapacity`); it is NOT the
            // unknown state, which is `kvBackend` itself being absent.
            kvBackendFallbackReason: clampedKVBackendFallbackReason,
            stepsExecuted: Int64(wedgeMonitor.lastStepsSample),
            admits: Int64(wedgeMonitor.admits),
            firstTokensEmitted: Int64(wedgeMonitor.firstTokens),
            secondsSinceLastStep: wedgeMonitor.secondsSinceLastStep(now: now),
            secondsSinceLastFirstToken: wedgeMonitor.secondsSinceLastFirstToken(now: now),
            wedgeSuspected: wedgeMonitor.wedgeSuspected(now: now),
            evalInFlightMs: evalInFlightMs,
            telemetry: slotTelemetry,
            prefixCache: prefixCacheTelemetry.snapshot(),
            pagedStorage: pagedStorageTelemetry.snapshot(
                snapshot.pagedStorage.flatMap(PagedStorageTelemetryCapture.init))
        )
    }

    /// Longest fallback reason the heartbeat will carry, in Characters. The
    /// reasons are built from interpolated errors
    /// (`"kernel_preflight: \(error)"`), so their length is bounded by
    /// whatever MLX/Metal produced — and unlike the once-per-load telemetry
    /// event, this rides EVERY heartbeat of every slot. Truncation loses tail
    /// detail, never the leading class token the coordinator groups on.
    ///
    /// The coordinator clamps again, at 1024 BYTES
    /// (`registry.maxKVFallbackReasonBytes`), deliberately looser: 200
    /// Characters is at most ~800 bytes, so a conforming provider never
    /// reaches that clamp, and the coordinator's copy exists because it must
    /// not trust this one. Raise this bound before raising that one.
    static let maxHeartbeatFallbackReasonLength = 200

    /// Clamp a fallback reason to the heartbeat budget. nil stays nil: the
    /// absence is the "did not degrade" signal and must never become "".
    ///
    /// `String.count` is O(n) grapheme-cluster counting and `prefix` walks the
    /// string again, so this runs ONCE per slot construction
    /// (`clampedKVBackendFallbackReason`) rather than per slot per heartbeat.
    static func heartbeatFallbackReason(_ reason: String?) -> String? {
        guard let reason else { return nil }
        guard reason.count > maxHeartbeatFallbackReasonLength else { return reason }
        return String(reason.prefix(maxHeartbeatFallbackReasonLength))
    }

    /// The committed bytes a heartbeat reports as `active_token_budget_used`.
    /// A native row can retain its reservation after client termination, so a
    /// native engine's ledger stands in until real retirement. GLM reports what
    /// its slot gate charges (`glm5NextCommittedBytes`): its engine's reserved
    /// bytes also keep the paged pool's retained segments, which the engine
    /// reuses for the next request.
    nonisolated static func heartbeatCommittedBytes(
        heldBytes: Int, engineReservedBytes: Int, tracksNativeShutdown: Bool,
        glm5NextHeldBytes: Int?
    ) -> Int {
        if let glm5NextHeldBytes { return glm5NextHeldBytes }
        return tracksNativeShutdown ? max(heldBytes, engineReservedBytes) : heldBytes
    }

    /// Number of requests currently active on this bridge (heartbeat
    /// aggregate `inferenceActive` input).
    public func activeRequestCount() -> Int {
        if tracksNativeShutdown || ownedEngine is CBv2NativeBlockEngine {
            let capacity = capacitySnapshot()
            // Early terminal delivery is not an idle/evictable native slot.
            // Include pending retirement and requests still owned by its queue.
            return max(Set(active.keys).union(pendingSubmissionIDs).count,
                capacity.activeRequests + capacity.waitingRequests)
        }
        return active.count
    }

    /// This engine's live-KV admission ceiling in bytes.
    /// The heartbeat (`EngineV2Runtime.capacitySummary`) uses it as the
    /// grant input to the live budget clamp
    /// (`EngineV2KVSizing.liveEngineKVBytesBudget`); the slot factory sizes
    /// LATER engines against `slotKVBytesClaim()` — this figure PLUS the
    /// cache budget — so Σ(engine ceilings + cache budgets) stays within
    /// the process-wide KV budget (`EngineV2KVSizing.engineKVBytesCapacity`).
    public func engineKVBytesCapacity() -> Int {
        capacitySnapshot().kvBytesCapacity
    }

    // MARK: - engine_v2.step_wedge

    /// Emit an `engine_health` telemetry event on a wedge-suspected
    /// transition (both edges), tagged `backend=engine_v2` with
    /// `operation=step_wedge` / `step_wedge_recovered`. Runs on the
    /// heartbeat path — off the inference hot path — and only on edges so
    /// it stays cheap fleet-wide.
    func emitStepWedgeTransitionIfNeeded(now: ContinuousClock.Instant) {
        let suspected = wedgeMonitor.wedgeSuspected(now: now)
        guard suspected != lastWedgeSuspectedEmitted else { return }
        lastWedgeSuspectedEmitted = suspected

        let operation = suspected ? "step_wedge" : "step_wedge_recovered"
        let event = TelemetryEvent(
            source: .provider,
            severity: suspected ? .warn : .info,
            kind: .engineHealth,
            message: suspected
                ? "engine_v2: step wedge suspected"
                : "engine_v2: step wedge recovered"
        ).withFields(wedgeHealthFields(operation: operation, now: now))
        emit(event)
    }

    /// NON-PRIVATE wedge/engine-health field set — the same shape the
    /// legacy `BatchScheduler.engineHealthFields` emitted (operational
    /// counters + timestamps only), tagged `backend=engine_v2`. Shared by the
    /// step-wedge transition events above and the self-restart events
    /// (`EngineV2Bridge+Liveness`).
    func wedgeHealthFields(
        operation: String, now: ContinuousClock.Instant
    ) -> [String: AnyCodableValue] {
        [
            "component": .string("engine"),
            "operation": .string(operation),
            "backend": .string("engine_v2"),
            "model": .string(modelId),
            "steps_executed": .int(wedgeMonitor.lastStepsSample),
            "admits": .int(wedgeMonitor.admits),
            "first_tokens_emitted": .int(wedgeMonitor.firstTokens),
            "consecutive_admits_without_first_token":
                .int(wedgeMonitor.consecutiveAdmitsWithoutFirstToken),
            "seconds_since_last_step": .double(wedgeMonitor.secondsSinceLastStep(now: now)),
            "seconds_since_last_first_token":
                .double(wedgeMonitor.secondsSinceLastFirstToken(now: now)),
            "num_running": .int(active.count),
            "wedge_suspected": .bool(wedgeMonitor.wedgeSuspected(now: now)),
        ]
    }
}
