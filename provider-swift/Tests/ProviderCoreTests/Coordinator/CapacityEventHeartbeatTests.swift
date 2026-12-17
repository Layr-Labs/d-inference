// Event-triggered heartbeat policy (routing v2, Phase 1): materiality
// detection against the last published payload, the 2/s rate cap with
// trailing-edge coalescing (driven with a synthetic clock — the throttle is
// a pure state machine), and per-connection capacity_seq monotonicity.

import Foundation
import Testing
@testable import ProviderCore

private func slot(
    model: String = "org/model-a",
    state: String = "running",
    numRunning: UInt32 = 1,
    numWaiting: UInt32 = 0,
    used: Int64 = 1000,
    max: Int64 = 9000,
    queued: Int64 = 0
) -> BackendSlotCapacity {
    BackendSlotCapacity(
        model: model,
        state: state,
        numRunning: numRunning,
        numWaiting: numWaiting,
        activeTokens: 0,
        maxTokensPotential: 0,
        activeTokenBudgetUsed: used,
        activeTokenBudgetMax: max,
        queuedTokenBudget: queued)
}

private func capacity(_ slots: [BackendSlotCapacity]) -> BackendCapacity {
    BackendCapacity(
        slots: slots,
        gpuMemoryActiveGb: 1,
        gpuMemoryPeakGb: 1,
        gpuMemoryCacheGb: 0,
        totalMemoryGb: 64)
}

// MARK: - Materiality

@Test func firstRebuildAndSlotRosterChangesAreMaterial() {
    let current = capacity([slot()])
    // Nothing published yet.
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: nil, current: current))
    // Model loaded (roster grew).
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: capacity([]),
        current: current))
    // Model unloaded/evicted (roster shrank).
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: capacity([slot(), slot(model: "org/model-b")]),
        current: current))
    // Identical payload: nothing to push.
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: current, current: current))
}

@Test func loadTransitionWithoutASlotIsMaterial() {
    let before = capacity([])
    var loading = before
    loading.loadTransitionActive = true
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: before, current: loading))
    var settled = loading
    settled.loadTransitionActive = false
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: loading, current: settled))
}

@Test func wholeMacServiceOwnershipIsMaterialWithoutSlotOrTokenChanges() {
    let legacy = capacity([slot(state: "idle", numRunning: 0, used: 0)])
    var idle = legacy
    idle.wholeMacServiceUsed = 0
    var preSubmit = idle
    preSubmit.wholeMacServiceUsed = 1.0 / 24.0
    var retiring = idle
    retiring.wholeMacServiceUsed = 1
    var retired = retiring
    retired.wholeMacServiceUsed = 23.0 / 24.0

    for (before, after) in [(legacy, idle), (idle, preSubmit), (preSubmit, idle),
                            (retiring, retired), (retired, legacy)] {
        #expect(CapacityHeartbeatMateriality.isMaterial(previous: before, current: after))
        // Publishing that ownership state collapses the delta; the heartbeat
        // throttle remains the owner of coalescing repeated rebuilds.
        #expect(!CapacityHeartbeatMateriality.isMaterial(previous: after, current: after))
    }
}

@Test func wholeMacServiceAttemptReplacementIsMaterialAtTheSameTotal() {
    var before = capacity([])
    before.wholeMacServiceUsed = 1.0 / 16
    before.wholeMacServiceReservations = [.init(id: UUID().uuidString, usedFraction: 1.0 / 16)]
    var after = before
    after.wholeMacServiceReservations = [.init(id: UUID().uuidString, usedFraction: 1.0 / 16)]
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: before, current: after))
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: after, current: after))
}

@Test func serviceRetirementProtocolSupportIsMaterialWithoutUsageChanges() {
    let legacy = capacity([])
    var current = legacy
    current.wholeMacServiceRetirementProtocol = 1
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: legacy, current: current))
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: current, current: legacy))
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: current, current: current))
}

@Test func admissionCompletionAndHealthTransitionsAreMaterial() {
    let base = capacity([slot(numRunning: 1)])
    // Request admitted / completed: numRunning moved.
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: base, current: capacity([slot(numRunning: 2)])))
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: base, current: capacity([slot(numRunning: 0)])))
    // Queue depth moved.
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: base, current: capacity([slot(numWaiting: 1)])))
    // Slot crashed / entered recovery reload.
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: base, current: capacity([slot(state: "crashed")])))
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: base, current: capacity([slot(state: "reloading")])))
}

@Test func idleConcurrencyChangesAreMaterialWithoutTokenBudgetChanges() {
    var fallbackSlot = slot(state: "idle", numRunning: 0, used: 0)
    fallbackSlot.maxConcurrency = 16
    var expandedSlot = fallbackSlot
    expandedSlot.maxConcurrency = 48
    let fallback = capacity([fallbackSlot])
    let expanded = capacity([expandedSlot])

    // Profile stays absent on both snapshots, so only the concurrency gate
    // can trigger publication. Both withdrawal and restoration must publish.
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: expanded, current: fallback))
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: fallback, current: expanded))
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: fallback, current: fallback))
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: expanded, current: expanded))
}

@Test func profileQualificationChangesAreMaterialAtTheSameConcurrency() {
    var qualifiedSlot = slot(state: "idle", numRunning: 0, used: 0)
    qualifiedSlot.maxConcurrency = 16
    qualifiedSlot.performanceProfile = .init(
        id: "reviewed-a", runtimeRevision: "runtime-a", contextTokens: 32_768)
    let qualified = capacity([qualifiedSlot])
    let replacements: [ServingPerformanceProfileReference?] = [
        nil,
        .init(id: "reviewed-b", runtimeRevision: "runtime-a", contextTokens: 32_768),
        .init(id: "reviewed-a", runtimeRevision: "runtime-b", contextTokens: 32_768),
        .init(id: "reviewed-a", runtimeRevision: "runtime-a", contextTokens: 65_536),
    ]
    for reference in replacements {
        var changedSlot = qualifiedSlot
        changedSlot.performanceProfile = reference
        let changed = capacity([changedSlot])
        // Count, token budget and concurrency stay fixed. Presence and every
        // reviewed-reference field affect coordinator admission qualification.
        #expect(CapacityHeartbeatMateriality.isMaterial(previous: qualified, current: changed))
        #expect(CapacityHeartbeatMateriality.isMaterial(previous: changed, current: qualified))
        #expect(!CapacityHeartbeatMateriality.isMaterial(previous: changed, current: changed))
    }
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: qualified, current: qualified))
}

@Test func tokenBudgetShiftsUseFloorAndFractionThresholds() {
    // Available budget = max − used − queued = 8000.
    let base = capacity([slot(used: 1000, max: 9000)])
    // Large budget (available 100k): the 1024-token floor is the binding
    // threshold (10% would be 10k).
    let big = capacity([slot(used: 0, max: 100_000)])
    #expect(!CapacityHeartbeatMateriality.isMaterial(
        previous: big, current: capacity([slot(used: 1023, max: 100_000)])))
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: big, current: capacity([slot(used: 1024, max: 100_000)])))

    // Small budget: the 10% fraction binds below the 1024 floor.
    // available 5000 → 10% = 500.
    let small = capacity([slot(used: 4000, max: 9000)])
    #expect(!CapacityHeartbeatMateriality.isMaterial(
        previous: small, current: capacity([slot(used: 4499, max: 9000)])))
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: small, current: capacity([slot(used: 4500, max: 9000)])))

    // Queued budget counts against availability the same way.
    #expect(CapacityHeartbeatMateriality.isMaterial(
        previous: base, current: capacity([slot(used: 1000, max: 9000, queued: 2048)])))
}

@Test func opposingPerSlotBudgetShiftsNeverCancel() {
    // Model A loses 50k tokens while model B gains 50k: the aggregate is
    // unchanged, but A's coordinator ledger is now stale-optimistic by 50k —
    // exactly the staleness event heartbeats exist to push out. Material.
    let before = capacity([
        slot(model: "org/model-a", used: 10_000, max: 100_000),
        slot(model: "org/model-b", used: 60_000, max: 100_000),
    ])
    let after = capacity([
        slot(model: "org/model-a", used: 60_000, max: 100_000),
        slot(model: "org/model-b", used: 10_000, max: 100_000),
    ])
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: before, current: after))
}

@Test func multiSlotRosterBelowAllThresholdsStaysNonMaterial() {
    // Two slots each drift well under both the 1024-token floor and the 10%
    // fraction, and the aggregate drift (300 + 200 = 500) stays under both
    // too: no heartbeat.
    let before = capacity([
        slot(model: "org/model-a", used: 10_000, max: 100_000),
        slot(model: "org/model-b", used: 20_000, max: 100_000),
    ])
    let after = capacity([
        slot(model: "org/model-a", used: 10_300, max: 100_000),
        slot(model: "org/model-b", used: 20_200, max: 100_000),
    ])
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: before, current: after))
}

@Test func distributedSubThresholdDriftsStillTripTheAggregateFloor() {
    // Three slots each shift 400 tokens — below the per-slot floor and
    // fraction — but the fleet total moves 1200 ≥ the 1024 floor: the
    // aggregate check retains this signal on top of the per-slot rule.
    let before = capacity([
        slot(model: "org/model-a", used: 10_000, max: 100_000),
        slot(model: "org/model-b", used: 10_000, max: 100_000),
        slot(model: "org/model-c", used: 10_000, max: 100_000),
    ])
    let after = capacity([
        slot(model: "org/model-a", used: 10_400, max: 100_000),
        slot(model: "org/model-b", used: 10_400, max: 100_000),
        slot(model: "org/model-c", used: 10_400, max: 100_000),
    ])
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: before, current: after))
}

// MARK: - Throttle (deterministic clock)

@Test func throttleForwardsOnlyBoundedIntervals() {
    let key = CapacityHeartbeatThrottle.environmentKey
    #expect(CapacityHeartbeatThrottle.minInterval == .milliseconds(150))
    for value in ["150", "500", "2000", "999"] {
        #expect(LaunchAgent.passthroughEnvironment(from: [key: value])[key] == value)
    }
    for value in ["149", "2001", "0", "-1", " 150", "0150", "off"] {
        #expect(LaunchAgent.passthroughEnvironment(from: [key: value])[key] == nil)
    }
}

@Test func throttleSendsImmediatelyOutsideCapWindow() {
    var throttle = CapacityHeartbeatThrottle()
    let t0 = ContinuousClock.Instant.now
    let first = throttle.noteMaterialChange(now: t0)
    #expect(first == .sendNow)
    // Past the window: immediate again.
    let second = throttle.noteMaterialChange(now: t0.advanced(by: .milliseconds(150)))
    #expect(second == .sendNow)
}

@Test func throttleCoalescesInsideCapWindowAndGuaranteesTrailingSend() {
    var throttle = CapacityHeartbeatThrottle()
    let t0 = ContinuousClock.Instant.now
    let immediate = throttle.noteMaterialChange(now: t0)
    #expect(immediate == .sendNow)

    // 50ms later: inside the 150ms window → exactly one trailing send scheduled
    // at window end (100ms out).
    let t1 = t0.advanced(by: .milliseconds(50))
    let scheduled = throttle.noteMaterialChange(now: t1)
    #expect(scheduled == .scheduled(after: .milliseconds(100)))

    // Further changes inside the window coalesce into that one send.
    let t2 = t0.advanced(by: .milliseconds(100))
    let coalescedA = throttle.noteMaterialChange(now: t2)
    let coalescedB = throttle.noteMaterialChange(now: t2)
    #expect(coalescedA == .coalesced)
    #expect(coalescedB == .coalesced)

    // The trailing timer fires: the send must happen (never dropped) and is
    // accounted against the cap.
    let t3 = t0.advanced(by: .milliseconds(150))
    let fired = throttle.takeScheduledSend(now: t3)
    #expect(fired)
    // Duplicate service of the same verdict is refused.
    let refired = throttle.takeScheduledSend(now: t3)
    #expect(!refired)

    // The trailing send restarted the cap window: an immediate change is
    // throttled again.
    let t4 = t3.advanced(by: .milliseconds(50))
    let rethrottled = throttle.noteMaterialChange(now: t4)
    #expect(rethrottled == .scheduled(after: .milliseconds(100)))
}

@Test func throttleEnforcesSteadyStateRateCap() {
    var throttle = CapacityHeartbeatThrottle()
    let t0 = ContinuousClock.Instant.now
    var sends = 0
    // A non-urgent change every 50ms for one second.
    var scheduledAt: ContinuousClock.Instant?
    for i in 0..<20 {
        let now = t0.advanced(by: .milliseconds(50 * i))
        if let due = scheduledAt, now >= due {
            if throttle.takeScheduledSend(now: due) { sends += 1 }
            scheduledAt = nil
        }
        switch throttle.noteMaterialChange(now: now) {
        case .sendNow:
            sends += 1
        case .scheduled(let after):
            scheduledAt = now.advanced(by: after)
        case .coalesced:
            break
        }
    }
    if let due = scheduledAt {
        if throttle.takeScheduledSend(now: due) { sends += 1 }
    }
    // 1s of continuous churn at a 150ms min interval: ≤ 8 sends land inside
    // the window [t0, t0+1.05s] — never one per 50ms change (20).
    #expect(sends <= 8)
    #expect(sends >= 6)
}

@Test func urgentAvailabilityEdgesAreClassifiedCorrectly() {
    let running = capacity([slot(state: "running", numRunning: 1, numWaiting: 0, used: 2000)])
    let idle = capacity([slot(state: "idle", numRunning: 0, numWaiting: 0, used: 0)])
    // running -> idle is urgent.
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: running, current: idle))
    // idle -> running is NOT urgent (admit stays steady-state throttled).
    #expect(!CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: idle, current: running))
    // First rebuild (previous == nil) returns false (already sends immediately).
    #expect(!CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: nil, current: idle))

    // numRunning decreasing (2 -> 1) and numWaiting decreasing (2 -> 1) are urgent.
    let busy2 = capacity([slot(state: "running", numRunning: 2, numWaiting: 0)])
    let busy1 = capacity([slot(state: "running", numRunning: 1, numWaiting: 0)])
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: busy2, current: busy1))
    #expect(!CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: busy1, current: busy2))

    let waiting2 = capacity([slot(state: "running", numRunning: 1, numWaiting: 2)])
    let waiting1 = capacity([slot(state: "running", numRunning: 1, numWaiting: 1)])
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: waiting2, current: waiting1))
    #expect(!CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: waiting1, current: waiting2))

    // Both entering and recovering from reloading/crashed are urgent so
    // swap-start ("reloading") and crash edges are never throttled after a
    // 0 ms running -> idle heartbeat.
    let reloading = capacity([slot(state: "reloading", numRunning: 0)])
    let crashed = capacity([slot(state: "crashed", numRunning: 0)])
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: reloading, current: idle))
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: crashed, current: idle))
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: idle, current: reloading))
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: idle, current: crashed))

    // Slot removal (victim unload / eviction) is urgent.
    let twoSlots = capacity([
        slot(model: "org/model-a", state: "idle", numRunning: 0, used: 0),
        slot(model: "org/model-b", state: "idle", numRunning: 0, used: 0),
    ])
    let oneSlot = capacity([
        slot(model: "org/model-a", state: "idle", numRunning: 0, used: 0),
    ])
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: twoSlots, current: oneSlot))

    // Both loadTransitionActive edges (true -> false and false -> true) are urgent.
    var loading = idle
    loading.loadTransitionActive = true
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: loading, current: idle))
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: idle, current: loading))

    // wholeMacServiceUsed dropping is urgent (native retirement freeing headroom).
    var serviceBusy = idle
    serviceBusy.wholeMacServiceUsed = 1.0
    var serviceFree = idle
    serviceFree.wholeMacServiceUsed = 0.0
    #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: serviceBusy, current: serviceFree))
    #expect(!CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: serviceFree, current: serviceBusy))
}

@Test func urgentAvailabilityEdgeBypassesThrottleAndCancelsTrailingTimer() {
    var throttle = CapacityHeartbeatThrottle()
    let t0 = ContinuousClock.Instant.now
    // Admit heartbeat sends immediately.
    let admitVerdict = throttle.noteMaterialChange(now: t0, urgent: false)
    #expect(admitVerdict == .sendNow)
    // Prefill heartbeat 20ms later schedules a trailing send at +130ms.
    let t1 = t0.advanced(by: .milliseconds(20))
    let prefillVerdict = throttle.noteMaterialChange(now: t1, urgent: false)
    #expect(prefillVerdict == .scheduled(after: .milliseconds(130)))
    // Request finishes (running -> idle) at 40ms: urgent bypass sends NOW at 0ms
    // and cancels the pending trailing send so it never double-fires.
    let gen1 = throttle.trailingGeneration
    let t2 = t0.advanced(by: .milliseconds(40))
    let urgentVerdict = throttle.noteMaterialChange(now: t2, urgent: true)
    #expect(urgentVerdict == .sendNow)
    #expect(throttle.trailingGeneration != gen1)
    let cancelledFired = throttle.takeScheduledSend(now: t0.advanced(by: .milliseconds(150)), generation: gen1)
    #expect(!cancelledFired)
    // Non-urgent change right after urgent send schedules a new generation (gen2);
    // a stale timer from gen1 cannot consume gen2's scheduled send.
    let t3 = t2.advanced(by: .milliseconds(20))
    let postUrgentVerdict = throttle.noteMaterialChange(now: t3, urgent: false)
    #expect(postUrgentVerdict == .scheduled(after: .milliseconds(130)))
    let gen2 = throttle.trailingGeneration
    #expect(gen2 != gen1)
    let staleGenFired = throttle.takeScheduledSend(now: t3, generation: gen1)
    #expect(!staleGenFired)
    let currentGenFired = throttle.takeScheduledSend(now: t2.advanced(by: .milliseconds(150)), generation: gen2)
    #expect(currentGenFired)
}

// MARK: - capacity_seq monotonicity (per connection)

@Test func stampAndPublishAdvancesSeqMonotonicallyAndResetsPerConnection() {
    let state = ProviderState()
    let payload = capacity([slot()])

    // Nil capacity (startup, nothing rebuilt yet): no stamp, no seq burn.
    #expect(state.stampAndPublishHeartbeatCapacity(nil) == nil)
    #expect(state.publishedCapacity == nil)

    let first = state.stampAndPublishHeartbeatCapacity(payload)
    let second = state.stampAndPublishHeartbeatCapacity(payload)
    let third = state.stampAndPublishHeartbeatCapacity(payload)
    #expect(first?.capacitySeq == 1)
    #expect(second?.capacitySeq == 2)
    #expect(third?.capacitySeq == 3)
    // The published snapshot is exactly the last stamped payload.
    #expect(state.publishedCapacity?.capacitySeq == 3)

    // Reconnect: seq restarts at 1 and the stale snapshot is dropped.
    state.resetCapacitySession()
    #expect(state.publishedCapacity == nil)
    #expect(state.stampAndPublishHeartbeatCapacity(payload)?.capacitySeq == 1)
}

@Test func heartbeatPublicationProjectsDrainOntoPreviouslyCapturedCapacity() throws {
    let state = ProviderState()
    let target = "org/model-a"
    let peer = "org/model-b"
    state.backendCapacity = capacity([
        slot(model: target, state: "idle", numRunning: 0, used: 400, queued: 200),
        slot(model: peer, state: "running", numRunning: 2, used: 3000),
    ])
    // Reproduce the two-lock heartbeat interleaving without timing or tasks:
    // capture the old payload, begin the drain, then publish that old payload.
    let capturedBeforeDrain = try #require(state.backendCapacity)
    state.setModelAdmissionDraining(target, true)
    let stamped = try #require(state.stampAndPublishHeartbeatCapacity(capturedBeforeDrain))
    let wire = try JSONDecoder().decode(BackendCapacity.self, from: JSONEncoder().encode(stamped))
    let published = try #require(state.publishedCapacity)
    for payload in [wire, published] {
        #expect(payload.capacitySeq == 1)
        let draining = try #require(payload.slots.first { $0.model == target })
        #expect(draining.state == "reloading")
        #expect(draining.numRunning == 0)
        #expect(draining.activeTokenBudgetUsed == 400)
        #expect(draining.activeTokenBudgetMax == 9000)
        #expect(draining.queuedTokenBudget == 200)
        let unaffected = try #require(payload.slots.first { $0.model == peer })
        #expect(unaffected.state == "running")
        #expect(unaffected.numRunning == 2)
        #expect(unaffected.activeTokenBudgetUsed == 3000)
        #expect(payload.gpuMemoryActiveGb == capturedBeforeDrain.gpuMemoryActiveGb)
    }
    #expect(capturedBeforeDrain.slots.first?.state == "idle")
    #expect(state.refusingNewWork(forModel: target))
    #expect(!state.refusingNewWork(forModel: peer))

    state.setModelAdmissionDraining(target, false)
    // Clearing the fence alone keeps the projected snapshot conservative.
    #expect(state.backendCapacity?.slots.first?.state == "reloading")
    state.backendCapacity = capacity([
        slot(model: target, state: "idle", numRunning: 0, used: 0),
        slot(model: peer, state: "running", numRunning: 2, used: 3000),
    ])
    let reopened = try #require(state.stampAndPublishHeartbeatCapacity(state.backendCapacity))
    #expect(reopened.capacitySeq == 2)
    #expect(reopened.slots.first?.state == "idle")
    #expect(state.publishedCapacity?.slots.first?.state == "idle")
    #expect(!state.refusingNewWork(forModel: target))
}

@Test func deadlineQualificationChangesAreMaterialWithoutServingPolicyChanges() {
    var initial = slot(state: "idle", numRunning: 0, used: 0)
    initial.deadlineProfile = .init(profile: deadlineCalibrationProfileFixture())
    let original = capacity([initial])
    var changed = initial
    changed.deadlineProfile = nil
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: original, current: capacity([changed])))
    #expect(CapacityHeartbeatMateriality.isMaterial(previous: capacity([changed]), current: original))
    let changes: [(inout DeadlinePerformanceProfileReference) -> Void] = [
        { $0.configuredContextTokens += 1 }, { $0.effectiveMaxConcurrency += 1 },
        { $0.prefillChunkSize += 1 }, { $0.maxConcurrentPartialPrefills += 1 },
        { $0.mixedPrefillTokenCap = 128 }, { $0.soloPrefillStripeTokens = nil }
    ]
    for mutate in changes {
        changed = initial
        mutate(&changed.deadlineProfile!)
        #expect(CapacityHeartbeatMateriality.isMaterial(previous: original, current: capacity([changed])))
    }
    #expect(!CapacityHeartbeatMateriality.isMaterial(previous: original, current: original))
    #expect(initial.performanceProfile == nil)
}

@Test func promptWorkContractChangesAreMaterialAtUnchangedCapacity() {
    let legacy = capacity([slot(state: "idle", numRunning: 0, used: 0)])
    var original = legacy
    original.slots[0].promptWorkIdentity = .init(modelArtifactHash: String(repeating: "a", count: 64),
        promptContractID: String(repeating: "b", count: 64))
    var revised = original
    revised.slots[0].promptWorkIdentity = .init(modelArtifactHash: String(repeating: "a", count: 64),
        promptContractID: String(repeating: "c", count: 64))
    for (before, after) in [(legacy, original), (original, revised), (revised, legacy)] {
        #expect(CapacityHeartbeatMateriality.isMaterial(previous: before, current: after))
        #expect(!CapacityHeartbeatMateriality.isMaterial(previous: after, current: after))
    }
}
