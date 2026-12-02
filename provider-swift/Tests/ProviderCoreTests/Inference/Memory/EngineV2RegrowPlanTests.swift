// Copyright © 2026 Eigen Labs.
//
// The regrow plan (pure). It returns the re-slice's own split whenever that
// keeps every known survivor at or above min(floor, previous grant). Only
// where the split breaks that bound do the floor rules apply: an unknown
// floor holds its slot, known slots keep min(floor, previous), and (with the
// idle-unload switch on) a DURABLE contraction unloads idle survivors by the
// load-time LRU. Every case that still falls short reports the shortfall.

import Foundation
import Testing

@testable import ProviderCore

@Suite("EngineV2 regrow plan (pure)")
struct EngineV2RegrowPlanTests {
    private static let gib = 1 << 30
    private static let now = ContinuousClock.now

    private static func slot(
        _ id: String, rate: Int = 20_480, previous: Int, floor: Int,
        usedSecondsAgo: Int = 0, loadedSecondsAgo: Int = 3_600,
        tier: EngineV2KVSizing.RegrowVictimTier = .idle
    ) -> EngineV2KVSizing.RegrowSlot {
        .init(
            slot: .init(modelId: id, fp16KVBytesPerToken: rate, maxContextLength: 131_072),
            previousGrant: previous, floor: floor,
            lastUsed: now.advanced(by: .seconds(-usedSecondsAgo)),
            loadedAt: now.advanced(by: .seconds(-loadedSecondsAgo)),
            tier: tier)
    }

    /// The plan against `budget`; the durable budget defaults to the same
    /// (no transient reservation) and the idle-unload switch to off.
    private static func plan(
        _ survivors: [EngineV2KVSizing.RegrowSlot], budget: UInt64,
        durable: UInt64? = nil, idleUnload: Bool = false
    ) -> EngineV2KVSizing.RegrowPlan {
        EngineV2KVSizing.regrowPlan(
            survivors: survivors, fleetKVBudgetBytes: budget,
            durableFleetKVBudgetBytes: durable ?? budget, allowIdleVictims: idleUnload)
    }

    /// The re-slice's own split of `survivors` (the base), floors included.
    private static func base(_ survivors: [EngineV2KVSizing.RegrowSlot], budget: UInt64) -> [String: Int] {
        var floors: [String: Int] = [:]
        for survivor in survivors { floors[survivor.slot.modelId] = survivor.floor }
        return EngineV2KVSizing.resliceGrants(
            existing: survivors.map(\.slot), newcomer: nil,
            fleetKVBudgetBytes: budget, minimumGrantBytes: floors)
    }

    private static func sum(_ plan: EngineV2KVSizing.RegrowPlan) -> UInt64 {
        plan.targets.values.reduce(UInt64(0)) { $0 + UInt64($1) }
    }

    // MARK: - The floor rules, where the base breaks a known bound

    @Test("an unknown floor keeps its slot and doesn't turn the others proportional")
    func unknownFloorHoldsItsSlot() {
        let unknown = Self.slot("unknown", rate: 65_536, previous: 8 * Self.gib, floor: .max)
        let known = Self.slot("known", rate: 1_024, previous: 4 * Self.gib, floor: Self.gib)
        let budget = UInt64(13 * Self.gib)
        let plan = Self.plan([unknown, known], budget: budget)
        #expect(plan.targets["unknown"] == 8 * Self.gib, "an unknown floor keeps its previous grant")
        #expect((plan.targets["known"] ?? 0) >= Self.gib, "a known slot keeps at least min(floor, previous)")
        #expect(plan.victims.isEmpty, "no unload while everything fits")
        #expect(Self.sum(plan) <= budget, "the targets fit the budget")
    }

    @Test("Σ floors over budget but Σ min(floor, previous) within it: nobody below min(floor, previous)")
    func floorsOverBudgetButMinimaFit() {
        let starved = Self.slot("starved", rate: 65_536, previous: 2 * Self.gib, floor: 6 * Self.gib)
        let small = Self.slot("small", rate: 1_024, previous: 5 * Self.gib, floor: 4 * Self.gib)
        let budget = UInt64(7 * Self.gib)
        let plan = Self.plan([starved, small], budget: budget)
        #expect((plan.targets["starved"] ?? 0) >= 2 * Self.gib, "a starved slot keeps its previous grant")
        #expect((plan.targets["small"] ?? 0) >= 4 * Self.gib, "a small-weight slot keeps its floor")
        #expect(plan.victims.isEmpty, "no unload while Σ min(floor, previous) fits")
        #expect(Self.sum(plan) <= budget, "the targets fit the budget")
    }

    @Test("a contraction unloads the least recently used idle survivor (switch on)")
    func contractionUnloadsTheLRU() {
        let old = Self.slot("old", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 600)
        let recent = Self.slot("recent", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 5)
        let budget = UInt64(4 * Self.gib)
        let plan = Self.plan([recent, old], budget: budget, idleUnload: true)
        #expect(plan.victims == ["old"], "the least recently used survivor is the victim")
        #expect((plan.targets["recent"] ?? 0) >= 3 * Self.gib, "the kept survivor stays at or above its floor")
        #expect(plan.targets["old"] == 0, "the victim's target is zero")
        #expect(Self.sum(plan) <= budget, "the targets fit the budget")
    }

    @Test("an exact LRU tie unloads the most recently loaded (switch on)")
    func exactTieUnloadsMostRecentlyLoaded() {
        let older = Self.slot("older-load", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 60, loadedSecondsAgo: 7_200)
        let newer = Self.slot("newer-load", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 60, loadedSecondsAgo: 120)
        let plan = Self.plan([older, newer], budget: UInt64(4 * Self.gib), idleUnload: true)
        #expect(plan.victims == ["newer-load"], "an exact LRU tie unloads the most recently loaded")
    }

    @Test("a survivor with requests in flight is never a victim (switch on)")
    func inFlightIsNeverAVictim() {
        let busy = Self.slot("busy", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 900, tier: .inFlightOnly)
        let idle = Self.slot("idle", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 30, tier: .idle)
        let plan = Self.plan([busy, idle], budget: UInt64(4 * Self.gib), idleUnload: true)
        #expect(plan.victims == ["idle"], "an in-flight survivor is never a victim")
    }

    @Test("a pinned or held survivor is never a victim (switch on)")
    func neverTierIsNotAVictim() {
        let pinned = Self.slot("pinned", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 900, tier: .never)
        let idle = Self.slot("idle", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 30, tier: .idle)
        let plan = Self.plan([pinned, idle], budget: UInt64(4 * Self.gib), idleUnload: true)
        #expect(plan.victims == ["idle"], "a never-tier survivor is skipped for the victim")
        #expect((plan.targets["pinned"] ?? 0) >= 3 * Self.gib, "a never-tier survivor keeps at least its grant")
    }

    @Test("a just-loaded survivor is not the first victim (switch on)")
    func justLoadedIsNotFirst() {
        let justLoaded = Self.slot("just-loaded", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 2, loadedSecondsAgo: 2)
        let stale = Self.slot("stale", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 3_000, loadedSecondsAgo: 9_000)
        let plan = Self.plan([justLoaded, stale], budget: UInt64(4 * Self.gib), idleUnload: true)
        #expect(plan.victims == ["stale"], "a load counts as a use, so the stale survivor goes first")
    }

    @Test("a lone survivor over budget shrinks to the budget and is never unloaded")
    func loneSurvivorShrinks() {
        let lone = Self.slot("lone", previous: 6 * Self.gib, floor: 4 * Self.gib)
        let plan = Self.plan([lone], budget: UInt64(3 * Self.gib), idleUnload: true)
        #expect(plan.victims.isEmpty, "the only survivor is never unloaded")
        #expect(plan.targets["lone"] == 3 * Self.gib, "the lone survivor shrinks to the budget")
        #expect(plan.shortfallBytes == Self.gib, "the shortfall names floor minus budget")
    }

    @Test("T1: idle victims first, then the base split over the busy survivors (switch on)")
    func idleFirstThenTheBaseSplit() {
        let idle = Self.slot("idle", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 30)
        let busyA = Self.slot("busy-a", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 900, tier: .inFlightOnly)
        let busyB = Self.slot("busy-b", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 600, tier: .inFlightOnly)
        let budget = UInt64(5 * Self.gib)
        let busySplit = Self.base([busyA, busyB], budget: budget)
        let plan = Self.plan([idle, busyA, busyB], budget: budget, idleUnload: true)
        #expect(plan.victims == ["idle"], "T1: the idle survivor goes, a busy one never")
        #expect(plan.targets["busy-a"] == busySplit["busy-a"] && plan.targets["busy-b"] == busySplit["busy-b"],
            "T1: the busy survivors take the base split of the budget")
        #expect(Self.sum(plan) <= budget, "T1: the targets fit the budget")
    }

    @Test("T1 off: with the switch off the same set keeps everyone at the base split")
    func idleUnloadOffKeepsEveryone() {
        let idle = Self.slot("idle", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 30)
        let busyA = Self.slot("busy-a", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 900, tier: .inFlightOnly)
        let busyB = Self.slot("busy-b", previous: 3 * Self.gib, floor: 3 * Self.gib,
            usedSecondsAgo: 600, tier: .inFlightOnly)
        let budget = UInt64(5 * Self.gib)
        let plan = Self.plan([idle, busyA, busyB], budget: budget)
        #expect(plan.victims.isEmpty, "T1 off: nobody is unloaded")
        #expect(plan.targets == Self.base([idle, busyA, busyB], budget: budget), "T1 off: the base split")
        #expect(Self.sum(plan) <= budget, "T1 off: the targets fit the budget")
    }

    @Test("T2: every survivor busy: no victim, the base split, Σ = budget, and the shortfall")
    func allBusyKeepsTheBaseSplit() {
        let a = Self.slot("a", previous: 8 * Self.gib, floor: 4 * Self.gib, usedSecondsAgo: 900, tier: .inFlightOnly)
        let b = Self.slot("b", previous: 8 * Self.gib, floor: 4 * Self.gib, usedSecondsAgo: 60, tier: .inFlightOnly)
        let budget = UInt64(6 * Self.gib)
        let plan = Self.plan([a, b], budget: budget, idleUnload: true)
        #expect(plan.victims.isEmpty, "T2: no busy survivor is unloaded")
        #expect(plan.targets["a"] == 3 * Self.gib && plan.targets["b"] == 3 * Self.gib, "T2: the base split, 3 / 3")
        #expect(Self.sum(plan) == budget, "T2: Σ = budget")
        #expect(plan.shortfallBytes == 2 * Self.gib, "T2: the shortfall is Σ min(floor, previous) minus the budget")
    }

    @Test("K3: switch off, a contraction with an idle candidate keeps everyone and reports the shortfall")
    func idleUnloadOffContraction() {
        let old = Self.slot("old", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 600)
        let recent = Self.slot("recent", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 5)
        let budget = UInt64(4 * Self.gib)
        let plan = Self.plan([recent, old], budget: budget)
        #expect(plan.victims.isEmpty, "K3: no victim with the switch off")
        #expect(plan.targets == Self.base([recent, old], budget: budget), "K3: the base split")
        #expect(Self.sum(plan) <= budget, "K3: the targets fit the budget")
        #expect(plan.shortfallBytes == 2 * Self.gib, "K3: the shortfall is Σ min(floor, previous) minus the budget")
    }

    // MARK: - The durable budget (switch on)

    @Test("A1: a transient contraction whose durable budget fits unloads nobody")
    func transientContractionKeepsTheIdle() {
        let old = Self.slot("old", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 600)
        let recent = Self.slot("recent", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 5)
        let budget = UInt64(4 * Self.gib)
        let plan = Self.plan([recent, old], budget: budget, durable: UInt64(6 * Self.gib), idleUnload: true)
        #expect(plan.victims.isEmpty, "A1: no unload for a transient contraction")
        #expect(plan.targets == Self.base([recent, old], budget: budget), "A1: the base split of the real budget")
        #expect(Self.sum(plan) <= budget, "A1: the targets fit the real budget")
        #expect(plan.shortfallBytes == 2 * Self.gib, "A1: the shortfall against the real budget")
    }

    @Test("A2: a durable contraction unloads the least recently used idle survivor")
    func durableContractionUnloadsTheIdle() {
        let old = Self.slot("old", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 600)
        let recent = Self.slot("recent", previous: 3 * Self.gib, floor: 3 * Self.gib, usedSecondsAgo: 5)
        let budget = UInt64(4 * Self.gib)
        let plan = Self.plan([recent, old], budget: budget, durable: budget, idleUnload: true)
        #expect(plan.victims == ["old"], "A2: a durable contraction unloads the LRU idle survivor")
        #expect(plan.targets["old"] == 0, "A2: the victim's target is zero")
    }

    // MARK: - The minimal deviation: the base wherever it keeps known bounds

    @Test("the converse: a base share one byte below min(floor, previous) applies the floor rules")
    func baseOneByteBelowAppliesTheRules() {
        let floor = 2 * Self.gib
        let unknown = Self.slot("unknown", previous: Self.gib, floor: .max)
        let known = Self.slot("known", previous: 4 * Self.gib, floor: floor)
        let budget = UInt64(2 * (floor - 1))
        #expect(Self.base([unknown, known], budget: budget)["known"] == floor - 1,
            "the fixture's base share is one byte below the known floor")
        let plan = Self.plan([unknown, known], budget: budget)
        #expect((plan.targets["known"] ?? 0) >= floor, "the converse: the known slot keeps its floor")
    }

    @Test("pin: a base share exactly at min(floor, previous) returns the base")
    func baseExactlyAtTheBoundIsKept() {
        let floor = 2 * Self.gib
        let unknown = Self.slot("unknown", previous: Self.gib, floor: .max)
        let known = Self.slot("known", previous: 4 * Self.gib, floor: floor)
        let budget = UInt64(2 * floor)
        let plan = Self.plan([unknown, known], budget: budget)
        #expect(plan.targets == Self.base([unknown, known], budget: budget), "boundary: the base is returned")
        #expect(plan.targets["known"] == floor, "boundary: the known share sits exactly at its floor")
        #expect(plan.victims.isEmpty, "boundary: no victim")
    }

    @Test("pin E1: floors 1 / 3 that the proportional split clears keep 4.5 / 4.5")
    func e1ProportionalSplitKept() {
        let a = Self.slot("a", previous: 5 * Self.gib, floor: Self.gib)
        let b = Self.slot("b", previous: 5 * Self.gib, floor: 3 * Self.gib)
        let plan = Self.plan([a, b], budget: UInt64(9 * Self.gib))
        #expect(plan.targets["a"] == 9 * Self.gib / 2 && plan.targets["b"] == 9 * Self.gib / 2, "E1: 4.5 / 4.5")
        #expect(plan.victims.isEmpty, "E1: no victim")
    }

    @Test("pin E1 control: floors 1 / 5 go floors-first in the base, 2.5 / 6.5")
    func e1ControlFloorsFirst() {
        let a = Self.slot("a", previous: 5 * Self.gib, floor: Self.gib)
        let b = Self.slot("b", previous: 5 * Self.gib, floor: 5 * Self.gib)
        let plan = Self.plan([a, b], budget: UInt64(9 * Self.gib))
        #expect(plan.targets["a"] == 5 * Self.gib / 2 && plan.targets["b"] == 13 * Self.gib / 2,
            "E1 control: 2.5 / 6.5")
    }

    @Test("pin E2: an unknown-floor slot beside a known one takes the base split, idle or busy",
          arguments: [EngineV2KVSizing.RegrowVictimTier.idle, .inFlightOnly])
    func e2UnknownFloorTakesTheBase(tier: EngineV2KVSizing.RegrowVictimTier) {
        let unknown = Self.slot("unknown", previous: 6 * Self.gib, floor: .max, tier: tier)
        let known = Self.slot("known", previous: 4 * Self.gib, floor: 2 * Self.gib, tier: .inFlightOnly)
        let plan = Self.plan([unknown, known], budget: UInt64(8 * Self.gib), idleUnload: true)
        #expect(plan.targets["unknown"] == 4 * Self.gib && plan.targets["known"] == 4 * Self.gib, "E2: 4 / 4")
        #expect(plan.victims.isEmpty, "E2: no victim")
    }

    @Test("each victim is judged against the durable budget the ones before it free (switch on)")
    func eachVictimSeesWhatTheOnesBeforeItFree() {
        let a = Self.slot("a", previous: 4 * Self.gib, floor: Self.gib, usedSecondsAgo: 300)
        let b = Self.slot("b", previous: 4 * Self.gib, floor: Self.gib, usedSecondsAgo: 200)
        let c = Self.slot("c", previous: 4 * Self.gib, floor: Self.gib, usedSecondsAgo: 100)
        let budget = UInt64(3 * Self.gib / 2)
        // One durable budget for every victim: a, then b.
        let fixed = Self.plan([a, b, c], budget: budget, idleUnload: true)
        #expect(fixed.victims == ["a", "b"], "a fixed durable budget unloads the two least recently used")
        // Each unload frees 1 GiB of weights: once a goes, b's and c's floors fit.
        let freeing = EngineV2KVSizing.regrowPlan(
            survivors: [a, b, c], fleetKVBudgetBytes: budget,
            durableFleetKVBudgetBytesExcluding: { budget + UInt64($0.count) * UInt64(Self.gib) },
            allowIdleVictims: true)
        #expect(freeing.victims == ["a"], "once a's weights are freed, b and c keep their slots")
        #expect(freeing.targets["a"] == 0, "the victim's target is ceiling 0")
        #expect(Self.sum(freeing) <= budget, "the targets fit the live budget")
    }

    @Test("pin r8: an unknown-only set takes the base split with no victim, even switched on")
    func unknownOnlyTakesTheBase() {
        let first = Self.slot("unknown-old", previous: 5 * Self.gib, floor: .max, usedSecondsAgo: 600)
        let second = Self.slot("unknown-new", previous: 5 * Self.gib, floor: .max, usedSecondsAgo: 5)
        let budget = UInt64(6 * Self.gib)
        let plan = Self.plan([first, second], budget: budget, idleUnload: true)
        #expect(plan.victims.isEmpty, "r8: no victim when no known slot breaks its bound")
        #expect(plan.targets["unknown-old"] == 3 * Self.gib && plan.targets["unknown-new"] == 3 * Self.gib,
            "r8: the base split, 3 / 3")
        #expect(Self.sum(plan) <= budget, "r8: the targets fit the budget")
    }
}
