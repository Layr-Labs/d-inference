// Copyright © 2026 Eigen Labs.
//
// KV grant re-slicing for multi-model co-residency on the v2 engine
// (v0.7.5 — the root fix for the Jul 4–6 gemma postmortem layer 5).
//
// Before this, the FIRST v2 engine on a box claimed the entire KV budget as
// a construction-fixed ceiling; every later model found `remaining == 0`
// and silently fell back to the legacy scheduler (cap 24, eager decode,
// 2–3 tok/s at batch ≥ 4). With the engine's admission ceiling now
// runtime-resizable (`CBv2Engine.updateKVBytesCapacity`, mlx-swift-lm
// `cbv2/v075-engine`), the provider re-slices grants at every load/unload:
//
//   * ON LOAD: shrink existing engines to their fair shares FIRST, then
//     construct the newcomer with `fleetBudget − Σ(post-shrink shares)`.
//     Shrink semantics are safe by construction (engine-side): in-flight
//     reservations are untouched; new reserves fail (`capacityExhausted` →
//     the scheduler queues/preempts) until the pool drains below the new
//     ceiling.
//   * ON UNLOAD: grow survivors back to their re-sliced shares.
//
// Fair share ∝ `fp16KVBytesPerToken × min(maxContextLength, contextCap)`
// per model (equal split when any weight is unknown). A SINGLE-model box
// keeps the FULL fleet budget — sharing only starts at ≥ 2 v2 slots; a
// static budget/maxModelSlots split would strand ⅔ of the KV on dedicated
// boxes. Invariant: Σ(grants) ≤ fleetBudget at all times.
//
// Serviceability floor: a load whose re-slice would leave ANY slot below
// its floor (the 1 GiB `UnifiedMemoryCap.minimumLoadKVBytes` plus that
// slot's fixed request workspace and admission watermark) is REFUSED —
// fail loud (503, coordinator reroutes) rather than thrashing every
// co-resident model below serviceability. Given the floors, a split that
// would leave a slot below its floor is replaced by floors first and the
// remainder by weight, so only a budget smaller than Σ(floors) refuses.

import Foundation

extension EngineV2KVSizing {

    /// Context-length cap for re-slice weights: a 262k-context model must
    /// not claim 2× the share of a 131k one — beyond this, extra context
    /// stops earning budget (the fleet routes long-context work by
    /// token-budget admission, not by parking half the box's KV on it).
    static let resliceContextCap = 131_072

    /// One model's sizing inputs for `resliceGrants`.
    struct ResliceSlot: Sendable, Equatable {
        let modelId: String
        /// fp16 per-token KV rate (`SlotSizingSnapshot.fp16KVBytesPerToken`);
        /// ≤ 0 = unknown ⇒ the whole re-slice degrades to an equal split.
        let fp16KVBytesPerToken: Int
        /// Model context window; ≤ 0 = unknown (weight uses the cap alone).
        let maxContextLength: Int

        init(modelId: String, fp16KVBytesPerToken: Int, maxContextLength: Int) {
            self.modelId = modelId
            self.fp16KVBytesPerToken = fp16KVBytesPerToken
            self.maxContextLength = maxContextLength
        }
    }

    /// Fair-share KV grants for every v2 slot on the box (existing +
    /// optional newcomer), against the CURRENT fleet KV budget
    /// (`UnifiedMemoryCap.kvBudgetBytes` over Σ ALL resident weights,
    /// including the newcomer's). Pure policy:
    ///
    ///   * one slot ⇒ the full budget (never a static N-way split);
    ///   * ≥ 2 slots ⇒ share_i = budget × w_i / Σw with
    ///     w_i = rate_i × min(maxContext_i, 131_072);
    ///   * any unknown weight (rate ≤ 0) ⇒ equal split (degenerate);
    ///   * Σ(shares) ≤ budget always (floor division; the ≤ slot-count
    ///     remainder bytes are deliberately left unassigned).
    ///
    /// `minimumGrantBytes` (the floors `resliceMeetsServiceabilityFloor`
    /// checks) keeps the proportional result whenever it clears every
    /// floor. Otherwise, if Σ(floors) fits the budget, each slot gets its
    /// floor and the rest of the budget is split by the same weights; if it
    /// does not, the proportional result stands and the floor check refuses.
    ///
    /// Returns modelId → grant bytes. The caller enforces the
    /// serviceability floor (`resliceMeetsServiceabilityFloor`) on LOAD.
    static func resliceGrants(
        existing: [ResliceSlot],
        newcomer: ResliceSlot?,
        fleetKVBudgetBytes: UInt64,
        minimumGrantBytes: [String: Int]? = nil
    ) -> [String: Int] {
        var all = existing
        if let newcomer { all.append(newcomer) }
        guard !all.isEmpty else { return [:] }

        let budget = min(fleetKVBudgetBytes, UInt64(Int.max))

        // Single-model box: the full fleet budget, exactly as today.
        if all.count == 1 {
            return [all[0].modelId: Int(budget)]
        }

        let proportional = proportionalGrants(all, budget: budget)
        guard let minimumGrantBytes,
            !resliceMeetsServiceabilityFloor(proportional, minimumGrantBytes: minimumGrantBytes)
        else { return proportional }

        var floors: [Int] = []
        var floorTotal: UInt64 = 0
        for slot in all {
            let floor = serviceabilityFloor(slot.modelId, minimumGrantBytes: minimumGrantBytes)
            let (total, overflow) = floorTotal.addingReportingOverflow(UInt64(floor))
            guard floor < Int.max, !overflow, total <= budget else { return proportional }
            floors.append(floor)
            floorTotal = total
        }
        let remainder = proportionalGrants(all, budget: budget - floorTotal)
        var grants: [String: Int] = [:]
        for (slot, floor) in zip(all, floors) {
            grants[slot.modelId] = floor + (remainder[slot.modelId] ?? 0)
        }
        return grants
    }

    /// `budget` split across ≥ 2 slots by their weights (equal split when
    /// any rate is unknown), Σ ≤ budget.
    private static func proportionalGrants(_ all: [ResliceSlot], budget: UInt64) -> [String: Int] {
        // Per-model weights. Any unknown rate degrades the WHOLE slice to
        // an equal split — mixing real weights with a guessed one would
        // silently starve whichever side the guess was wrong about.
        var weights: [UInt64] = []
        weights.reserveCapacity(all.count)
        var degenerate = false
        for slot in all {
            guard slot.fp16KVBytesPerToken > 0 else {
                degenerate = true
                break
            }
            let context = slot.maxContextLength > 0
                ? min(slot.maxContextLength, resliceContextCap)
                : resliceContextCap
            let (w, overflow) = UInt64(slot.fp16KVBytesPerToken)
                .multipliedReportingOverflow(by: UInt64(context))
            weights.append(overflow ? .max : w)
        }
        if !degenerate {
            let total = weights.reduce(UInt64(0)) { partial, w in
                let (sum, overflow) = partial.addingReportingOverflow(w)
                return overflow ? .max : sum
            }
            degenerate = total == 0 || total == .max
        }

        var grants: [String: Int] = [:]
        if degenerate {
            let share = budget / UInt64(all.count)
            for slot in all { grants[slot.modelId] = Int(share) }
            return grants
        }

        let totalWeight = weights.reduce(UInt64(0), +)
        for (index, slot) in all.enumerated() {
            // budget × w / Σw without UInt64 overflow: budget ≤ Int.max
            // (2^63) and w/Σw ≤ 1, so route through Double for the ratio
            // and floor. Double's 52-bit mantissa can smear ≤ a few hundred
            // bytes at petabyte scales — irrelevant against GiB grants, and
            // always ≤ the true share + 1 ULP, re-clamped below.
            let ratio = Double(weights[index]) / Double(totalWeight)
            let share = UInt64(Double(budget) * ratio)
            grants[slot.modelId] = Int(min(share, budget))
        }
        // Re-clamp: floor arithmetic keeps Σ ≤ budget, but defend against
        // ULP smear pushing the sum over by shaving the largest grant.
        let sum = grants.values.reduce(0) { $0 + UInt64($1) }
        if sum > budget, let largest = grants.max(by: { $0.value < $1.value }) {
            let over = Int(sum - budget)
            grants[largest.key] = max(0, largest.value - over)
        }
        return grants
    }

    /// The serviceability floor a LOAD-time re-slice must clear for every
    /// slot: the same 1 GiB minimum-serveable-KV figure the post-load
    /// headroom guard (`UnifiedMemoryCap.loadIsServeable`) enforces. A
    /// grant below it means the slot would reject essentially every
    /// request at admission — so the LOAD is refused instead of thrashing
    /// every co-resident model below serviceability.
    static var minimumServiceableGrantBytes: UInt64 {
        UnifiedMemoryCap.minimumLoadKVBytes
    }

    /// True iff every grant clears the serviceability floor.
    ///
    /// `minimumGrantBytes` contains total slot floors: fixed request workspace,
    /// the actual admission policy, minimum KV, and any private cache carve.
    /// A newcomer has only the base floor until assembly can validate its real
    /// engine. Int.max is an unattainable floor, not a grant that can pass.
    static func resliceMeetsServiceabilityFloor(
        _ grants: [String: Int],
        minimumGrantBytes: [String: Int] = [:]
    ) -> Bool {
        grants.allSatisfy { modelId, grant in
            let floor = serviceabilityFloor(modelId, minimumGrantBytes: minimumGrantBytes)
            return floor < Int.max && grant >= floor
        }
    }

    /// One slot's floor from the `minimumGrantBytes` map (`serviceabilityFloor(declared:)`).
    private static func serviceabilityFloor(_ modelId: String, minimumGrantBytes: [String: Int]) -> Int {
        serviceabilityFloor(declared: minimumGrantBytes[modelId] ?? 0)
    }

    /// THE floor of one slot, for every load re-slice and every regrow: its
    /// declared total floor (fixed request workspace, admission watermark,
    /// minimum KV, private cache carve), never below the base
    /// `minimumServiceableGrantBytes`. An unknown floor (`Int.max`) stays unknown.
    static func serviceabilityFloor(declared: Int) -> Int {
        max(Int(clamping: minimumServiceableGrantBytes), declared)
    }

    // MARK: - Regrow (survivors only; LOAD paths keep `resliceGrants`)

    /// Which survivors a contracting regrow may unload, in preference order.
    enum RegrowVictimTier: Int, Sendable, Comparable {
        /// No eviction exclusion at all.
        case idle = 0
        /// Excluded only by requests in flight or a local request.
        case inFlightOnly = 1
        /// Pinned, held, unloading or upgrading: never a victim.
        case never = 2

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// One surviving slot as the regrow plan sees it.
    struct RegrowSlot: Sendable, Equatable {
        let slot: ResliceSlot
        /// The slot's engine grant before this regrow.
        let previousGrant: Int
        /// The slot's serviceability floor; `Int.max` means unknown.
        let floor: Int
        /// The load-time eviction's LRU signal: set at load and on every use.
        let lastUsed: ContinuousClock.Instant
        /// When the slot was loaded; breaks an exact `lastUsed` tie.
        let loadedAt: ContinuousClock.Instant
        let tier: RegrowVictimTier
    }

    /// The regrow's targets, and the survivors it unloads (in order).
    struct RegrowPlan: Sendable, Equatable {
        var targets: [String: Int]
        var victims: [String]
        /// How far the kept survivors fall short of what they should keep:
        /// Σ min(floor, previous grant) (an unknown floor: its previous
        /// grant) minus the budget. Nil when nothing falls short.
        var shortfallBytes: Int?
    }

    /// What new work gets, at every admission path, from a model a regrow is
    /// unloading (retryable: 503).
    static let regrowUnloadingRefusal = "model unloading to free memory"

    /// Plan a regrow of `survivors` against `fleetKVBudgetBytes`, with one
    /// durable budget for every victim (see the overload below).
    static func regrowPlan(
        survivors: [RegrowSlot], fleetKVBudgetBytes: UInt64,
        durableFleetKVBudgetBytes: UInt64, allowIdleVictims: Bool
    ) -> RegrowPlan {
        regrowPlan(
            survivors: survivors, fleetKVBudgetBytes: fleetKVBudgetBytes,
            durableFleetKVBudgetBytesExcluding: { _ in durableFleetKVBudgetBytes },
            allowIdleVictims: allowIdleVictims)
    }

    /// Plan a regrow of `survivors` against `fleetKVBudgetBytes`.
    /// `durableFleetKVBudgetBytesExcluding(victims)` is the same budget without
    /// its transient reservations (MTP staging, a native MiMo retirement) and
    /// without the weights of `victims`, the ones already chosen; idle victims
    /// are chosen against it, and only when `allowIdleVictims` is set. Each
    /// further victim is judged against the budget the ones before it leave,
    /// so a plan never unloads more than the durable budget needs.
    ///
    /// The re-slice's own split is kept wherever it leaves every survivor
    /// with a known floor at or above min(floor, previous grant). Only where
    /// it doesn't:
    ///   * an unknown floor (`Int.max`) holds its previous grant;
    ///   * known slots get their floors if they fit beside those, else
    ///     min(floor, previous), and the rest of the budget by weight;
    ///   * with `allowIdleVictims`, while those minimums exceed the DURABLE
    ///     budget, the least recently used idle survivor is unloaded (an
    ///     exact tie unloads the most recently loaded), never the last one;
    ///   * if the minimums still exceed the real budget, the re-slice's own
    ///     split of the kept survivors stands, and `shortfallBytes` says by
    ///     how much they fall short.
    static func regrowPlan(
        survivors: [RegrowSlot], fleetKVBudgetBytes: UInt64,
        durableFleetKVBudgetBytesExcluding durableBudget: (Set<String>) -> UInt64,
        allowIdleVictims: Bool
    ) -> RegrowPlan {
        let budget = min(fleetKVBudgetBytes, UInt64(Int.max))
        let base = regrowBaseSplit(survivors, budget: budget)
        if survivors.allSatisfy({ $0.floor == Int.max || (base[$0.slot.modelId] ?? 0) >= regrowMinimum($0) }) {
            return RegrowPlan(targets: base, victims: [], shortfallBytes: nil)
        }
        var kept = survivors
        var victims: [String] = []
        if allowIdleVictims {
            while kept.count > 1 {
                let durable = min(durableBudget(Set(victims)), UInt64(Int.max))
                guard regrowMinimums(kept, budget: durable).total > durable,
                    let victim = kept.filter({ $0.tier == .idle }).min(by: regrowUnloadsBefore)
                else { break }
                victims.append(victim.slot.modelId)
                kept.removeAll { $0.slot.modelId == victim.slot.modelId }
            }
        }
        let minimums = regrowMinimums(kept, budget: budget)
        var targets: [String: Int]
        var shortfall: Int?
        if minimums.total > budget {
            targets = regrowBaseSplit(kept, budget: budget)
            shortfall = Int(clamping: minimums.total - budget)
        } else {
            targets = [:]
            let known = kept.filter { $0.floor != Int.max }
            for survivor in kept where survivor.floor == Int.max {
                targets[survivor.slot.modelId] = survivor.previousGrant
            }
            let remainder = known.isEmpty
                ? [:] : proportionalGrants(known.map(\.slot), budget: budget - minimums.total)
            for survivor in known {
                let floor = minimums.bySlot[survivor.slot.modelId] ?? 0
                let (sum, overflow) = floor.addingReportingOverflow(remainder[survivor.slot.modelId] ?? 0)
                targets[survivor.slot.modelId] = overflow ? Int.max : sum
            }
        }
        for victim in victims { targets[victim] = 0 }
        return RegrowPlan(targets: targets, victims: victims, shortfallBytes: shortfall)
    }

    /// The re-slice's own split of `survivors`, their floors included.
    private static func regrowBaseSplit(_ survivors: [RegrowSlot], budget: UInt64) -> [String: Int] {
        var floors: [String: Int] = [:]
        for survivor in survivors { floors[survivor.slot.modelId] = survivor.floor }
        return resliceGrants(
            existing: survivors.map(\.slot), newcomer: nil,
            fleetKVBudgetBytes: budget, minimumGrantBytes: floors)
    }

    /// What a survivor keeps at least: min(floor, previous grant); an unknown
    /// floor keeps its previous grant.
    private static func regrowMinimum(_ survivor: RegrowSlot) -> Int {
        survivor.floor == Int.max
            ? max(0, survivor.previousGrant)
            : min(regrowFloor(survivor), max(0, survivor.previousGrant))
    }

    /// A known floor, by the one floor rule (`serviceabilityFloor(declared:)`).
    private static func regrowFloor(_ survivor: RegrowSlot) -> Int {
        serviceabilityFloor(declared: survivor.floor)
    }

    /// Each survivor's base before the remainder: unknown floors hold their
    /// previous grant; known slots get their floors if Σ floors fits beside
    /// those, else min(floor, previous). `total` is the sum.
    private static func regrowMinimums(
        _ survivors: [RegrowSlot], budget: UInt64
    ) -> (bySlot: [String: Int], total: UInt64) {
        var fixed: UInt64 = 0
        var floors: UInt64 = 0
        for survivor in survivors {
            if survivor.floor == Int.max {
                let (sum, overflow) = fixed.addingReportingOverflow(UInt64(max(0, survivor.previousGrant)))
                fixed = overflow ? .max : sum
            } else {
                let (sum, overflow) = floors.addingReportingOverflow(UInt64(regrowFloor(survivor)))
                floors = overflow ? .max : sum
            }
        }
        let floorsFit = fixed <= budget && floors <= budget - fixed
        var bySlot: [String: Int] = [:]
        var total = fixed
        for survivor in survivors where survivor.floor != Int.max {
            let value = floorsFit ? regrowFloor(survivor) : regrowMinimum(survivor)
            bySlot[survivor.slot.modelId] = value
            let (sum, overflow) = total.addingReportingOverflow(UInt64(value))
            total = overflow ? .max : sum
        }
        return (bySlot, total)
    }

    /// The load-time LRU: the least recently used goes first; an exact tie
    /// sends the most recently loaded first.
    private static func regrowUnloadsBefore(_ a: RegrowSlot, _ b: RegrowSlot) -> Bool {
        if a.lastUsed != b.lastUsed { return a.lastUsed < b.lastUsed }
        return a.loadedAt > b.loadedAt
    }
}
