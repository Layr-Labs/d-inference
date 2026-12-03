// Copyright © 2026 Eigen Labs.
//
// The EngineV2 KV regrow, owned once for both hosts (`ProviderLoop`,
// `StandaloneServer`). After an unload, or a load that failed after its
// re-slice, the survivors are re-sliced to the fleet KV budget, each kept at
// or above its floor where the budget allows (`EngineV2KVSizing.regrowPlan`).
// With `[backend] regrow_idle_unload`, an idle survivor is unloaded when the
// DURABLE budget can't keep every floor. A host supplies its reads and its
// unload; the plan, the victims and the order of every grant change live here.

import Foundation

/// One survivor of a regrow, as its host reads it.
struct EngineV2RegrowSurvivor: Sendable {
    let slot: EngineV2KVSizing.ResliceSlot
    /// The grant in force before this regrow (a restored victim gets exactly this back).
    let previousGrant: Int
    /// The slot's floor (`EngineV2Bridge.minimumServiceableGrantBytes`); `Int.max` is unknown.
    let minimumGrantBytes: Int
    let bridge: EngineV2Bridge
}

/// What a regrow logs. Each host words it in its own log.
enum EngineV2RegrowEvent: Sendable, Equatable {
    /// A victim goes: the survivors' floors exceed the durable budget.
    case unloadingIdle(String)
    /// A victim had work at ceiling 0; its grant is restored.
    case workAtZero(String)
    /// These victims turned busy; one re-plan follows without them.
    case replanning([String])
    /// The survivors fall this far short of their floors within the budget.
    case shortfall(bytes: Int, fleetBudget: UInt64)
    /// A queued victim was not unloaded; the regrow re-plans.
    case notUnloaded(String)
}

/// A host of the EngineV2 KV regrow. Its extension owns the regrow decision.
protocol EngineV2RegrowHost: Actor {
    /// `[backend] regrow_idle_unload`: whether a regrow may unload an idle survivor.
    var regrowIdleUnloadEnabled: Bool { get }
    /// Idle survivors a regrow chose to unload: ceiling 0, their unload queued.
    /// Every admission path refuses them; no later regrow counts them as survivors.
    var regrowPendingUnload: Set<String> { get set }
    /// The last regrow's shortfall (`RegrowPlan.shortfallBytes`), for tests.
    var lastRegrowShortfallBytes: Int? { get set }
    /// The queued victim unloads. Each one removes itself when it ends.
    var regrowUnloadTasks: [UUID: Task<Void, Never>] { get set }
    #if DEBUG
    /// Test seam: awaited at each `RegrowHoldPoint`.
    var regrowHoldForTesting: (@Sendable (RegrowHoldPoint) async -> Void)? { get }
    /// Test seam: while set, queued unloads wait.
    var regrowUnloadHeld: Bool { get set }
    #endif

    /// Whether native MiMo lets the regrow change grants now.
    func regrowReclamationAllowed() -> Bool
    /// The RAM-only tier follows the serving set, whatever native MiMo owns.
    func regrowRefreshHostMemoryBudget()
    /// The fleet KV budget without the weights of `modelIDs`; `durable` drops
    /// the transient reservations (MTP staging, a native MiMo retirement).
    func regrowFleetBudget(durable: Bool, excluding modelIDs: Set<String>) -> UInt64
    /// Every v2 slot that is not unloading and not a pending regrow victim.
    func regrowSurvivors() async -> [EngineV2RegrowSurvivor]
    /// One survivor as the plan sees it: its LRU signal and victim tier
    /// (`kept`: a victim that turned busy earlier in this regrow).
    func regrowPlanSlot(_ survivor: EngineV2RegrowSurvivor, kept: Bool) async -> EngineV2KVSizing.RegrowSlot
    /// The survivor is still idle by the host's own state. Synchronous, so the
    /// claim that follows it sees the same state.
    func regrowVictimIsIdle(_ survivor: EngineV2RegrowSurvivor) -> Bool
    /// The model still has a resident slot, its weights counted in the budget.
    func regrowIsResident(_ modelId: String) -> Bool
    /// The host's unload of a regrow victim. True when it unloaded.
    func performRegrowUnload(_ modelId: String) async -> Bool
    /// The host's serialized regrow entry (a re-plan after a failed unload).
    func resliceGrowSurvivors() async
    func regrowLog(_ event: EngineV2RegrowEvent)
}

extension EngineV2RegrowHost {
    /// The regrow. The caller serializes it with every other grant change
    /// (`ProviderLoop`: the re-slice gate; `StandaloneServer`: the load gate).
    ///
    /// Order of the grant changes:
    ///   * With victims, the survivors' shrinks come first, then each victim
    ///     goes to ceiling 0 and its unload is queued. A queued victim's
    ///     weights stay resident until its unload runs, so no survivor grows
    ///     while one is resident: the unload's own regrow grows them into what
    ///     it frees. Until then every ceiling fits the live budget.
    ///   * Without a victim: every shrink, then the grows (none while an
    ///     earlier regrow's victim is still resident).
    ///   * Before any grow, Σ ceilings never rises above its start: a victim
    ///     that turns out to have work gets back exactly its previous grant.
    ///   * A victim that turned busy means no grow in that pass, and one
    ///     re-plan without it as a victim.
    func runEngineV2Regrow() async {
        regrowRefreshHostMemoryBudget()
        guard regrowReclamationAllowed() else { return }
        // One read of the idle-unload switch for the whole regrow.
        let allowIdleVictims = regrowIdleUnloadEnabled
        // Victims that turned busy: never chosen again in this regrow.
        var kept: Set<String> = []
        // The plan, then at most ONE re-plan, and only if a victim turned busy.
        for pass in 0..<2 {
            let survivors = await regrowSurvivors()
            guard regrowReclamationAllowed(), !survivors.isEmpty else { return }
            let fleetBudget = regrowFleetBudget(durable: false, excluding: [])
            var slots: [EngineV2KVSizing.RegrowSlot] = []
            for survivor in survivors {
                slots.append(await regrowPlanSlot(survivor, kept: kept.contains(survivor.slot.modelId)))
            }
            // Each further victim is judged against the durable budget the
            // ones before it leave once their weights are freed.
            let plan = EngineV2KVSizing.regrowPlan(
                survivors: slots, fleetKVBudgetBytes: fleetBudget,
                durableFleetKVBudgetBytesExcluding: { regrowFleetBudget(durable: true, excluding: $0) },
                allowIdleVictims: allowIdleVictims)
            let victims = Set(plan.victims)
            // The survivors shrink before any victim's ceiling moves.
            let shrunkFirst = !victims.isEmpty
            if shrunkFirst {
                guard await applyRegrowTargets(
                    plan, to: survivors.filter { !victims.contains($0.slot.modelId) }, shrinks: true, grows: false)
                else { return }
            }
            var queued: Set<String> = []
            var missed: Set<String> = []
            for victim in plan.victims {
                guard let entry = survivors.first(where: { $0.slot.modelId == victim }) else { continue }
                // Still idle by the host's own state, read with no await before
                // the insert (every admission path refuses it from the insert on).
                guard regrowVictimIsIdle(entry) else {
                    missed.insert(victim)
                    continue
                }
                regrowPendingUnload.insert(victim)
                await entry.bridge.updateKVBytesCapacity(0)
                #if DEBUG
                if let hold = regrowHoldForTesting { await hold(.victimAtZero(victim)) }
                #endif
                // The witness at ceiling 0: no work on the bridge, its own
                // internal work included, and none by the host's state.
                guard await entry.bridge.activeRequestCount() == 0, regrowVictimIsIdle(entry) else {
                    await entry.bridge.updateKVBytesCapacity(entry.previousGrant)
                    regrowPendingUnload.remove(victim)
                    missed.insert(victim)
                    regrowLog(.workAtZero(victim))
                    continue
                }
                regrowLog(.unloadingIdle(victim))
                queueRegrowUnload(victim)
                queued.insert(victim)
            }
            let staying = survivors.filter { !queued.contains($0.slot.modelId) }
            if missed.isEmpty {
                recordRegrowShortfall(plan, fleetBudget: fleetBudget)
                _ = await applyRegrowTargets(plan, to: staying, shrinks: !shrunkFirst, grows: !regrowUnloadsPending)
                return
            }
            // The targets assumed the missed victims' bytes were freed:
            // shrinks only, then the one re-plan.
            guard await applyRegrowTargets(plan, to: staying.filter { !missed.contains($0.slot.modelId) },
                shrinks: !shrunkFirst, grows: false)
            else { return }
            kept.formUnion(missed)
            if pass == 0 {
                regrowLog(.replanning(missed.sorted()))
                #if DEBUG
                if let hold = regrowHoldForTesting { await hold(.replan) }
                #endif
                continue
            }
            // The re-plan missed too: the switch-off split of the rest, which
            // assumes nothing is freed, over their LIVE grants, re-read after
            // the shrinks, so every comparison is against the grant in force.
            let live = await regrowSurvivors()
            guard regrowReclamationAllowed(), !live.isEmpty else { return }
            let liveBudget = regrowFleetBudget(durable: false, excluding: [])
            // No victims in this split, so every tier is `.never` (`kept`).
            var liveSlots: [EngineV2KVSizing.RegrowSlot] = []
            for survivor in live { liveSlots.append(await regrowPlanSlot(survivor, kept: true)) }
            let off = EngineV2KVSizing.regrowPlan(
                survivors: liveSlots, fleetKVBudgetBytes: liveBudget,
                durableFleetKVBudgetBytes: regrowFleetBudget(durable: true, excluding: []),
                allowIdleVictims: false)
            recordRegrowShortfall(off, fleetBudget: liveBudget)
            _ = await applyRegrowTargets(off, to: live, shrinks: true, grows: !regrowUnloadsPending)
            return
        }
    }

    /// Test seam: wait for the unloads regrows queued, and any they queue.
    func awaitRegrowUnloadsForTesting() async {
        while let task = regrowUnloadTasks.values.first { await task.value }
    }

    /// Test seam: hold (true) or release (false) the unloads a regrow queues,
    /// so a test can act on a victim while its unload is pending. DEBUG only.
    func holdRegrowUnloadsForTesting(_ hold: Bool) {
        #if DEBUG
        regrowUnloadHeld = hold
        #endif
    }

    /// A victim a regrow queued is still resident: its weights still count in
    /// the live budget, so no survivor grows yet.
    private var regrowUnloadsPending: Bool {
        regrowPendingUnload.contains { regrowIsResident($0) }
    }

    /// A completed plan's shortfall, kept for tests and named in one log line.
    private func recordRegrowShortfall(_ plan: EngineV2KVSizing.RegrowPlan, fleetBudget: UInt64) {
        lastRegrowShortfallBytes = plan.shortfallBytes
        if let shortfall = plan.shortfallBytes {
            regrowLog(.shortfall(bytes: shortfall, fleetBudget: fleetBudget))
        }
    }

    /// A plan's targets for `survivors`: with `shrinks`, every shrink first, so
    /// Σ only falls until they're all in; then, with `grows`, the grows. False
    /// when native MiMo stopped reclamation part way.
    private func applyRegrowTargets(
        _ plan: EngineV2KVSizing.RegrowPlan, to survivors: [EngineV2RegrowSurvivor], shrinks: Bool, grows: Bool
    ) async -> Bool {
        if shrinks {
            for survivor in survivors {
                guard regrowReclamationAllowed() else { return false }
                if let target = plan.targets[survivor.slot.modelId], target < survivor.previousGrant {
                    await survivor.bridge.updateKVBytesCapacity(target)
                }
            }
        }
        guard grows else { return true }
        for survivor in survivors {
            guard regrowReclamationAllowed() else { return false }
            if let target = plan.targets[survivor.slot.modelId], target > survivor.previousGrant {
                await survivor.bridge.updateKVBytesCapacity(target)
            }
        }
        return true
    }

    /// A victim's unload runs outside the regrow's serialization (its own
    /// closing regrow takes it). The task removes itself when it ends.
    private func queueRegrowUnload(_ modelId: String) {
        let id = UUID()
        regrowUnloadTasks[id] = Task { [weak self] in await self?.runRegrowUnload(modelId, task: id) }
    }

    /// If the victim doesn't unload (a pin, a request or a command raced in),
    /// its mark clears and one regrow re-plans.
    private func runRegrowUnload(_ modelId: String, task id: UUID) async {
        #if DEBUG
        while regrowUnloadHeld { try? await Task.sleep(for: .milliseconds(5)) }
        #endif
        let unloaded = await performRegrowUnload(modelId)
        regrowPendingUnload.remove(modelId)
        if !unloaded {
            regrowLog(.notUnloaded(modelId))
            await resliceGrowSurvivors()
        }
        regrowUnloadTasks[id] = nil
    }
}
