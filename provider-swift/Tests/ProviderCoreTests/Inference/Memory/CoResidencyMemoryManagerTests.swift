import Foundation
import Testing

@testable import ProviderCore

@Suite("Co-residency memory policy (pure)")
struct CoResidencyMemoryManagerTests {
    private static let gib: UInt64 = 1 << 30

    private static func snapshot(
        totalGb: UInt64 = 128, systemAvailableGb: UInt64? = nil,
        activeGb: UInt64 = 0, cacheGb: UInt64 = 0, reserveGb: UInt64 = 4,
        activationGb: UInt64 = 6, minimumKVGb: UInt64 = 1,
        outstandingGb: UInt64 = 0, reclaimableHostGb: UInt64 = 0,
        reclaimableRetainedKVGb: UInt64 = 0
    ) -> CoResidencyMemoryPlanner.Snapshot {
        let available = systemAvailableGb ?? (totalGb - activeGb - cacheGb)
        return .init(
            totalBytes: totalGb * gib, systemAvailableBytes: available * gib,
            activeBytes: activeGb * gib, cacheBytes: cacheGb * gib,
            reserveBytes: reserveGb * gib, activationReserveBytes: activationGb * gib,
            minimumKVBytes: minimumKVGb * gib,
            outstandingReservationBytes: outstandingGb * gib,
            reclaimableHostBytes: reclaimableHostGb * gib,
            reclaimableRetainedKVBytes: reclaimableRetainedKVGb * gib)
    }

    private static func resident(
        _ id: String, weightsGb: UInt64, kvGrantGb: UInt64 = 2,
        kvFloorGb: UInt64 = 1, loadedAgo: Double = 3600,
        usedAgo: Double = 0, evictable: Bool = true
    ) -> CoResidencyMemoryPlanner.Resident {
        .init(
            modelId: id, weightsBytes: weightsGb * gib,
            kvGrantBytes: kvGrantGb * gib, kvFloorBytes: kvFloorGb * gib,
            loadedAgoSeconds: loadedAgo, usedAgoSeconds: usedAgo,
            isEvictable: evictable)
    }

    private static func request(
        _ id: String = "target", weightsGb: UInt64 = 10,
        allowEviction: Bool = true, evictedAgo: Double? = nil
    ) -> CoResidencyMemoryPlanner.Request {
        .init(
            modelId: id, weightsBytes: weightsGb * gib,
            allowEviction: allowEviction, lastEvictedAgoSeconds: evictedAgo)
    }

    // MARK: - Switch parsing

    @Test("co-residency switch is off unless explicitly enabled")
    func switchParsing() {
        #expect(!CoResidencyMemoryPolicy.isEnabled(environment: [:]))
        for off in ["", " ", "0", "off", "false", "no", "2", "on-ish"] {
            #expect(
                !CoResidencyMemoryPolicy.isEnabled(
                    environment: [CoResidencyMemoryPolicy.environmentKey: off]),
                "value \(off.debugDescription) must stay off")
        }
        for on in ["1", "true", "YES", " on "] {
            #expect(
                CoResidencyMemoryPolicy.isEnabled(
                    environment: [CoResidencyMemoryPolicy.environmentKey: on]))
            #expect(
                CoResidencyMemoryPolicy.isMmapWeightsEnabled(
                    environment: [CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey: on]))
        }
        #expect(!CoResidencyMemoryPolicy.isMmapWeightsEnabled(environment: [:]))
        for off in ["", " ", "0", "false", "no", "off", "2", "on-ish"] {
            #expect(!CoResidencyMemoryPolicy.isMmapWeightsEnabled(
                environment: [CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey: off]))
        }
    }

    // MARK: - Arithmetic parity with the parent gates

    @Test("available bytes match ModelLoadAdmission.freeForLoadGb")
    func availableParity() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 70, activeGb: 20, cacheGb: 8,
            reserveGb: 4, activationGb: 6, minimumKVGb: 1, outstandingGb: 3)
        let parent = ModelLoadAdmission.freeForLoadGb(
            totalBytes: snapshot.totalBytes,
            systemAvailableBytes: snapshot.systemAvailableBytes,
            gpuActiveBytes: snapshot.activeBytes, gpuCacheBytes: snapshot.cacheBytes,
            reserveBytes: snapshot.reserveBytes,
            outstandingReservationBytes: snapshot.outstandingReservationBytes)
        let ours = Double(CoResidencyMemoryPlanner.availableBytes(snapshot))
            / CoResidencyMemoryPlanner.bytesPerGiB
        #expect(abs(parent - ours) < 1e-9, "parent \(parent), policy \(ours)")
        // OS availability is the tighter bound in this sample.
        #expect(ours == 70 - 4 - 3)
    }

    @Test("required bytes match UnifiedMemoryCap.loadHeadroomBytes")
    func requiredParity() {
        let headroom = UnifiedMemoryCap.loadHeadroomBytes(
            activationReserveBytes: UnifiedMemoryCap.defaultActivationReserveBytes)
        let required = CoResidencyMemoryPlanner.requiredBytes(
            weightsBytes: 10 * Self.gib,
            activationReserveBytes: UnifiedMemoryCap.defaultActivationReserveBytes,
            minimumKVBytes: UnifiedMemoryCap.minimumLoadKVBytes)
        #expect(required == 10 * Self.gib + headroom)
    }

    // MARK: - Admission and non-evicting actions

    @Test("plenty of memory admits without actions")
    func admitsWithRoom() {
        let snapshot = Self.snapshot(totalGb: 128, systemAvailableGb: 100)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [], request: Self.request(weightsGb: 20))
        #expect(decision == .admit(
            availableBytes: 96 * Self.gib, requiredBytes: 27 * Self.gib))
    }

    @Test("reclaimable pools yield before any KV shrink or eviction")
    func reclaimsBeforeEvicting() {
        // Required: 10 weights + 6 activation + 1 min KV = 17 GiB.
        // Available: 21 - 4 reserve - 5 outstanding = 12 GiB (short by 5).
        // Releasing the 5 GiB host tier lowers committed bytes to 17: enough, no eviction.
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 21, activeGb: 0, cacheGb: 0,
            reserveGb: 4, activationGb: 6, minimumKVGb: 1, outstandingGb: 5,
            reclaimableHostGb: 5)
        let victim = Self.resident("resident-a", weightsGb: 40, kvGrantGb: 4)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [victim], request: Self.request())
        guard case .execute(let actions, _, _, let residual) = decision else {
            Issue.record("expected release action, got \(decision)")
            return
        }
        #expect(actions == [.releaseReclaimableMemory])
        #expect(residual == 0)
        #expect(!actions.contains { if case .evict = $0 { return true } else { return false } })
    }

    @Test("survivor KV slack shrinks toward floors before weights are evicted")
    func shrinksKVBeforeEviction() {
        // Required 17 GiB; available 10 GiB (short 7). No reclaimables.
        // Two idle survivors have 5 + 4 GiB slack; shrink in LRU order and
        // only by the 7 GiB shortfall.
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 14, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let fresher = Self.resident(
            "fresher", weightsGb: 20, kvGrantGb: 6, kvFloorGb: 1, usedAgo: 10)
        let older = Self.resident(
            "older", weightsGb: 20, kvGrantGb: 6, kvFloorGb: 1, usedAgo: 100)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [fresher, older], request: Self.request())
        guard case .execute(let actions, _, _, let residual) = decision else {
            Issue.record("expected shrink plan, got \(decision)")
            return
        }
        #expect(residual == 0)
        #expect(actions == [
            .shrinkKV(modelId: "older", fromBytes: 6 * Self.gib, toBytes: 1 * Self.gib),
            .shrinkKV(modelId: "fresher", fromBytes: 6 * Self.gib, toBytes: 4 * Self.gib),
        ])
        #expect(!actions.contains { if case .evict = $0 { return true } else { return false } })
    }

    @Test("an unknown KV floor is never shrunk")
    func unknownFloorUntouched() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 14, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        // floor > grant models an unprovable Int.max floor.
        let unknown = Self.resident(
            "unknown", weightsGb: 20, kvGrantGb: 4, kvFloorGb: 8, usedAgo: 100)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [unknown], request: Self.request())
        guard case .execute(let actions, _, _, let residual) = decision else {
            Issue.record("expected eviction plan, got \(decision)")
            return
        }
        #expect(!actions.contains { if case .shrinkKV = $0 { return true } else { return false } })
        #expect(actions == [.evict(modelId: "unknown")])
        #expect(residual == 0)
    }

    @Test("KV preshrink can be disabled")
    func preshrinkDisabled() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 14, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let resident = Self.resident(
            "resident", weightsGb: 20, kvGrantGb: 6, kvFloorGb: 1, usedAgo: 10)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [resident], request: Self.request(),
            configuration: .init(antiThrashWindowSeconds: 30, preshrinkKVBeforeEviction: false))
        guard case .execute(let actions, _, _, _) = decision else {
            Issue.record("expected eviction plan, got \(decision)")
            return
        }
        #expect(actions == [.evict(modelId: "resident")])
    }

    // MARK: - Eviction choice and feasibility

    @Test("eviction victims are least recently used first with deterministic ties")
    func evictionOrder() {
        // Required 17 GiB; available 2 GiB (reserve 4, activation 6, minKV 1,
        // system 13 -> 13-4=9? choose system 7 -> 3? use explicit values).
        // Use systemAvailable 1 GiB: available = 1 - 4? free 0? Instead pin
        // active so mlxFree is the tighter bound: total 128, active 124,
        // reserve 4 -> available 0, required 17 -> short 17. Each victim 10.
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let recent = Self.resident(
            "recent", weightsGb: 10, kvGrantGb: 1, kvFloorGb: 1, loadedAgo: 10, usedAgo: 1)
        let old = Self.resident(
            "old", weightsGb: 10, kvGrantGb: 1, kvFloorGb: 1, loadedAgo: 1000, usedAgo: 100)
        let tieOldLoad = Self.resident(
            "tie-old-load", weightsGb: 10, kvGrantGb: 1, kvFloorGb: 1,
            loadedAgo: 5000, usedAgo: 100)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [recent, old, tieOldLoad],
            request: Self.request(weightsGb: 10))
        guard case .execute(let actions, _, _, let residual) = decision else {
            Issue.record("expected eviction plan, got \(decision)")
            return
        }
        #expect(residual == 0)
        // Shortfall is 17: two victims needed. Older last use first; exact
        // last-use tie unloads the most recently loaded first.
        #expect(actions.count == 2)
        if case .evict(let first) = actions[0] {
            #expect(first == "old")
        } else { Issue.record("first action must evict") }
        if case .evict(let second) = actions[1] {
            #expect(second == "tie-old-load")
        } else { Issue.record("second action must evict") }
    }

    @Test("infeasible load refuses without evicting anything")
    func infeasibleRefuses() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let small = Self.resident("small", weightsGb: 5, usedAgo: 10)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [small], request: Self.request(weightsGb: 100))
        guard case .refuse(let refusal, _, _) = decision else {
            Issue.record("expected refusal, got \(decision)")
            return
        }
        #expect(refusal.reason == .insufficientMemory)
    }

    @Test("busy or pinned models are never chosen as victims")
    func protectedResidentsNotEvicted() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let busy = Self.resident(
            "busy", weightsGb: 100, kvGrantGb: 1, kvFloorGb: 1,
            usedAgo: 100, evictable: false)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [busy], request: Self.request(weightsGb: 10))
        guard case .refuse(let refusal, _, _) = decision else {
            Issue.record("expected refusal, got \(decision)")
            return
        }
        #expect(refusal.reason == .insufficientMemory)
    }

    @Test("eviction disabled refuses without actions or victims")
    func evictionDisabled() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let resident = Self.resident(
            "resident", weightsGb: 20, kvGrantGb: 1, kvFloorGb: 1)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [resident],
            request: Self.request(allowEviction: false))
        guard case .refuse(let refusal, _, _) = decision else {
            Issue.record("expected refusal, got \(decision)")
            return
        }
        #expect(refusal.reason == .evictionDisabled)
    }

    // MARK: - Anti-thrash guard

    @Test("a model evicted within the window cannot return by evicting another")
    func antiThrashRefusesPingPong() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let victim = Self.resident(
            "incumbent", weightsGb: 40, kvGrantGb: 1, kvFloorGb: 1,
            loadedAgo: 8, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [victim],
            request: Self.request("returning", weightsGb: 10, evictedAgo: 12))
        guard case .refuse(let refusal, _, _) = decision else {
            Issue.record("expected thrash refusal, got \(decision)")
            return
        }
        #expect(refusal.reason == .wouldThrash)
        #expect(refusal.victimModelId == "incumbent")
        #expect(abs((refusal.retryAfterSeconds ?? 0) - 18) < 1e-9)
    }

    @Test("the thrash guard expires and allows the swap-back after the window")
    func antiThrashExpires() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let victim = Self.resident(
            "incumbent", weightsGb: 40, kvGrantGb: 1, kvFloorGb: 1,
            loadedAgo: 8, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [victim],
            request: Self.request("returning", weightsGb: 10, evictedAgo: 31))
        guard case .execute(let actions, _, _, _) = decision else {
            Issue.record("expected eviction plan after window, got \(decision)")
            return
        }
        #expect(actions == [.evict(modelId: "incumbent")])
    }

    @Test("a returning model that fits without eviction is never refused for thrash")
    func antiThrashNotNeededWhenNoEviction() {
        let snapshot = Self.snapshot(totalGb: 128, systemAvailableGb: 100)
        let resident = Self.resident("incumbent", weightsGb: 40)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [resident],
            request: Self.request("returning", weightsGb: 10, evictedAgo: 1))
        guard case .admit = decision else {
            Issue.record("expected admit, got \(decision)")
            return
        }
    }

    @Test("a KV shrink that closes the gap avoids both eviction and the thrash refusal")
    func antiThrashSatisfiedByKVShrink() {
        // Short by 5 GiB; survivor KV slack 7 GiB, no eviction needed.
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 16, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let resident = Self.resident(
            "incumbent", weightsGb: 40, kvGrantGb: 8, kvFloorGb: 1, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [resident],
            request: Self.request("returning", weightsGb: 10, evictedAgo: 1))
        guard case .execute(let actions, _, _, let residual) = decision else {
            Issue.record("expected shrink plan, got \(decision)")
            return
        }
        #expect(residual == 0)
        #expect(actions == [.shrinkKV(
            modelId: "incumbent", fromBytes: 8 * Self.gib, toBytes: 3 * Self.gib)])
    }

    @Test("release is selected first even when systemAvailable binds")
    func releaseSelectedWhenSystemAvailableBinds() {
        let snapshot = CoResidencyMemoryPlanner.Snapshot(
            totalBytes: 128 * Self.gib, systemAvailableBytes: 10 * Self.gib,
            activeBytes: 20 * Self.gib, cacheBytes: 0, reserveBytes: 4 * Self.gib,
            activationReserveBytes: 6 * Self.gib, minimumKVBytes: Self.gib,
            outstandingReservationBytes: 0, reclaimableHostBytes: 0,
            reclaimableRetainedKVBytes: 20 * Self.gib)
        let victim = Self.resident(
            "victim", weightsGb: 40, kvGrantGb: 4, kvFloorGb: 4, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [victim],
            request: Self.request("newcomer", weightsGb: 10))
        guard case .execute(let actions, _, _, _) = decision else {
            Issue.record("expected plan with release first, got \(decision)")
            return
        }
        #expect(actions.first == .releaseReclaimableMemory)
    }

    private static func releasingSnapshot() -> CoResidencyMemoryPlanner.Snapshot {
        CoResidencyMemoryPlanner.Snapshot(
            totalBytes: 128 * gib, systemAvailableBytes: 10 * gib,
            activeBytes: 20 * gib, cacheBytes: 5 * gib, reserveBytes: 4 * gib,
            activationReserveBytes: 6 * gib, minimumKVBytes: gib,
            outstandingReservationBytes: 0, reclaimableHostBytes: 0,
            reclaimableRetainedKVBytes: 0)
    }

    private static func expectReleaseBeforeRefusal(
        _ decision: CoResidencyMemoryPlanner.Decision,
        expectedResidual: UInt64,
        _ label: String
    ) {
        guard case .execute(let actions, _, _, let residual) = decision else {
            Issue.record("\(label): expected release execute, got \(decision)")
            return
        }
        #expect(actions == [.releaseReclaimableMemory])
        #expect(residual == expectedResidual)
    }

    @Test("refusal with no evictable resident executes the pending release first")
    func refusalWithNoEvictableRunsReleaseFirst() {
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: Self.releasingSnapshot(), residents: [],
            request: Self.request("newcomer", weightsGb: 10))
        Self.expectReleaseBeforeRefusal(decision, expectedResidual: 11 * Self.gib, "E")
    }

    @Test("refusal with only protected residents executes the pending release first")
    func refusalWithProtectedResidentsRunsReleaseFirst() {
        let protected = Self.resident(
            "pinned", weightsGb: 40, kvGrantGb: 4, kvFloorGb: 4,
            usedAgo: 5, evictable: false)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: Self.releasingSnapshot(), residents: [protected],
            request: Self.request("newcomer", weightsGb: 10))
        Self.expectReleaseBeforeRefusal(decision, expectedResidual: 11 * Self.gib, "E2")
    }

    @Test("anti-thrash refusal executes the pending release before refusing")
    func antiThrashRefusalRunsReleaseFirst() {
        let victim = Self.resident(
            "victim", weightsGb: 40, kvGrantGb: 4, kvFloorGb: 4, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: Self.releasingSnapshot(), residents: [victim],
            request: Self.request("returning", weightsGb: 10, evictedAgo: 5))
        Self.expectReleaseBeforeRefusal(decision, expectedResidual: 11 * Self.gib, "E3")
    }

    @Test("allowEviction false never emits a KV shrink")
    func allowEvictionFalseNeverShrinks() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 16, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let resident = Self.resident(
            "elastic", weightsGb: 40, kvGrantGb: 10, kvFloorGb: 1, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [resident],
            request: Self.request("preload", weightsGb: 10, allowEviction: false))
        guard case .refuse(let refusal, _, _) = decision else {
            Issue.record("expected evictionDisabled refusal, got \(decision)")
            return
        }
        #expect(refusal.reason == .evictionDisabled)
    }

    @Test("retained-only reclaim is selected when mlxFree binds and avoids eviction")
    func retainedKVReclaimSelectedWhenMLXFreeBinds() {
        let snapshot = CoResidencyMemoryPlanner.Snapshot(
            totalBytes: 128 * Self.gib, systemAvailableBytes: 110 * Self.gib,
            activeBytes: 100 * Self.gib, cacheBytes: 0, reserveBytes: 4 * Self.gib,
            activationReserveBytes: 6 * Self.gib, minimumKVBytes: Self.gib,
            outstandingReservationBytes: 0, reclaimableHostBytes: 0,
            reclaimableRetainedKVBytes: 20 * Self.gib)
        let victim = Self.resident(
            "victim", weightsGb: 10, kvGrantGb: 4, kvFloorGb: 4, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [victim],
            request: Self.request("newcomer", weightsGb: 20))
        guard case .execute(let actions, _, _, _) = decision else {
            Issue.record("expected release plan, got \(decision)")
            return
        }
        #expect(actions == [CoResidencyMemoryPlanner.Action.releaseReclaimableMemory])
    }

    @Test("released host bytes are credited once in the reclaim projection")
    func releasedHostBytesCreditedOnce() {
        let snapshot = CoResidencyMemoryPlanner.Snapshot(
            totalBytes: 128 * Self.gib, systemAvailableBytes: 70 * Self.gib,
            activeBytes: 20 * Self.gib, cacheBytes: 0, reserveBytes: 4 * Self.gib,
            activationReserveBytes: 6 * Self.gib, minimumKVBytes: Self.gib,
            outstandingReservationBytes: 10 * Self.gib, reclaimableHostBytes: 10 * Self.gib,
            reclaimableRetainedKVBytes: 0)
        #expect(
            CoResidencyMemoryPlanner.availableBytes(snapshot, releasingReclaimable: true)
                == 66 * Self.gib)
    }

    @Test("a zero window disables the anti-thrash guard")
    func zeroWindowDisablesThrashGuard() {
        let snapshot = Self.snapshot(
            totalGb: 128, systemAvailableGb: 100, activeGb: 124, reserveGb: 4,
            activationGb: 6, minimumKVGb: 1)
        let victim = Self.resident(
            "incumbent", weightsGb: 40, kvGrantGb: 1, kvFloorGb: 1, usedAgo: 5)
        let decision = CoResidencyMemoryPlanner.plan(
            snapshot: snapshot, residents: [victim],
            request: Self.request("returning", weightsGb: 10, evictedAgo: 1),
            configuration: .init(antiThrashWindowSeconds: 0, preshrinkKVBeforeEviction: true))
        guard case .execute(let actions, _, _, _) = decision else {
            Issue.record("expected eviction plan, got \(decision)")
            return
        }
        #expect(actions == [.evict(modelId: "incumbent")])
    }
}
