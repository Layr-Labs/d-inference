import Foundation
import Testing

@testable import ProviderCore

@Suite("Model hot-swap planner")
struct ModelHotSwapPlannerTests {
    private static let gib: Double = 1024 * 1024 * 1024

    private static func memory(
        freeGb: Double, cacheGb: Double = 0, totalGb: Double = 64,
        reserveGb: Double = 0, headroomGb: Double = 2
    ) -> ModelHotSwapMemory {
        let total = UInt64(totalGb) * UInt64(gib)
        let reserve = UInt64(reserveGb) * UInt64(gib)
        let used = UInt64(max(0, totalGb - freeGb)) * UInt64(gib)
        return ModelHotSwapMemory(
            totalBytes: total, reserveBytes: reserve, headroomGb: headroomGb,
            gpuActiveBytes: used, reclaimableCacheGb: cacheGb)
    }

    private static func model(_ id: String, _ hash: String? = "hash", gb: Double) -> ModelHotSwapModel {
        ModelHotSwapModel(id: id, weightHash: hash, estimatedMemoryGb: gb)
    }

    // MARK: - Switch

    @Test("hot-swap switch is default-off and accepts only affirmative words")
    func switchParsing() {
        #expect(!ModelHotSwapSwitch.isEnabled(environment: [:]))
        #expect(!ModelHotSwapSwitch.isEnabled(environment: ["OTHER": "1"]))
        for value in ["", "0", "off", "false", "no", "2", "enabled"] {
            #expect(!ModelHotSwapSwitch.isEnabled(
                environment: [ModelHotSwapSwitch.environmentKey: value]), "\(value)")
        }
        for value in ["1", "on", "true", "yes", " ON ", "\ttrue\n", "Yes"] {
            #expect(ModelHotSwapSwitch.isEnabled(
                environment: [ModelHotSwapSwitch.environmentKey: value]), "\(value)")
        }
    }

    // MARK: - Selection planning

    @Test("selection keeps a same-hash survivor and schedules new loads on demand")
    func selectionKeepsSurvivorAndLoadsOnDemand() throws {
        let residents = [
            ModelHotSwapResident(id: "a", weightHash: "ha", weightsGb: 8, lastUsedSeq: 1),
        ]
        let plan = ModelHotSwapPlanner.planSelection(
            models: [Self.model("a", "ha", gb: 10), Self.model("b", "hb", gb: 12)],
            residents: residents,
            memory: Self.memory(freeGb: 10))
        let body = try #require(plan.body)
        #expect(body.survivors.map(\.id) == ["a"])
        #expect(body.retirements.isEmpty)
        #expect(body.needsLoad == ["b"])
        #expect(body.loads.first?.reason == .onDemandSelection)
        #expect(body.publishedModelIDs == ["a", "b"])
        #expect(body.steps == [
            .advertise(modelIDs: ["a", "b"]),
            .load(modelID: "b", reason: .onDemandSelection),
        ])
        #expect(!body.zeroGap)
        #expect(body.restoresOnFailure.isEmpty)
    }

    @Test("selection retires removed and changed-hash residents largest first")
    func selectionRetiresLargestFirst() throws {
        let residents = [
            ModelHotSwapResident(id: "removed-small", weightHash: "s", weightsGb: 5),
            ModelHotSwapResident(id: "changed", weightHash: "old", weightsGb: 40),
            ModelHotSwapResident(id: "removed-mid", weightHash: "m", weightsGb: 10),
        ]
        let plan = ModelHotSwapPlanner.planSelection(
            models: [Self.model("changed", "new", gb: 40)],
            residents: residents,
            memory: Self.memory(freeGb: 0))
        let body = try #require(plan.body)
        #expect(body.retirements.map(\.modelID) == ["changed", "removed-mid", "removed-small"])
        #expect(body.retirements.map(\.reason) == [.weightHashChanged, .removedFromSelection, .removedFromSelection])
        #expect(body.survivors.isEmpty)
        #expect(body.needsLoad == ["changed"])
        #expect(body.restoresOnFailure == ["changed", "removed-mid", "removed-small"])
        #expect(body.steps.prefix(3).map { step -> String? in
            if case .retire(let id, _) = step { return id }
            return nil
        } == ["changed", "removed-mid", "removed-small"])
    }

    @Test("selection with missing resident hash is fail-closed and retires it")
    func selectionMissingHashRetires() throws {
        let plan = ModelHotSwapPlanner.planSelection(
            models: [Self.model("a", "ha", gb: 10)],
            residents: [ModelHotSwapResident(id: "a", weightHash: nil, weightsGb: 9)],
            memory: Self.memory(freeGb: 10))
        let body = try #require(plan.body)
        #expect(body.retirements.map(\.modelID) == ["a"])
        #expect(body.retirements.first?.reason == .weightHashChanged)
        #expect(body.survivors.isEmpty)
        #expect(body.needsLoad == ["a"])
    }

    @Test("selection refuses a model over the memory cap before any retirement")
    func selectionRefusesOversizeModel() {
        let plan = ModelHotSwapPlanner.planSelection(
            models: [Self.model("big", "hb", gb: 57)],
            residents: [ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 30)],
            memory: Self.memory(freeGb: 0, totalGb: 64, reserveGb: 6, headroomGb: 2))
        let refusal = plan.refusal
        guard case .exceedsMemoryCap(let modelID, let required, let limit)? = refusal else {
            Issue.record("expected exceedsMemoryCap, got \(String(describing: refusal))")
            return
        }
        #expect(modelID == "big")
        #expect(abs(required - 59) < 0.0001)
        #expect(abs(limit - 58) < 0.0001)
        #expect(plan.body == nil)
    }

    @Test("selection rejects empty, duplicate and nonpositive targets")
    func selectionValidation() {
        #expect(ModelHotSwapPlanner.planSelection(
            models: [], residents: [], memory: Self.memory(freeGb: 1))
            .refusal?.message.isEmpty == false)
        #expect(ModelHotSwapPlanner.planSelection(
            models: [Self.model("a", gb: 1), Self.model("a", gb: 1)],
            residents: [], memory: Self.memory(freeGb: 1)).refusal != nil)
        #expect(ModelHotSwapPlanner.planSelection(
            models: [Self.model("a", gb: 0)],
            residents: [], memory: Self.memory(freeGb: 1)).refusal != nil)
        #expect(ModelHotSwapPlanner.planSelection(
            models: [Self.model("a", gb: .infinity)],
            residents: [], memory: Self.memory(freeGb: 1)).refusal != nil)
    }

    // MARK: - Load admission planning

    @Test("load fits free memory without eviction")
    func loadFitsWithoutEviction() throws {
        let residents = [
            ModelHotSwapResident(id: "kept", weightHash: "hk", weightsGb: 8),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "hn", gb: 10),
            residents: residents,
            memory: Self.memory(freeGb: 12))
        let body = try #require(plan.body)
        #expect(body.evictions.isEmpty)
        #expect(body.survivors.map(\.id) == ["kept"])
        #expect(body.steps == [.load(modelID: "new", reason: .coldLoad)])
        #expect(body.needsLoad == ["new"])
    }

    @Test("resident target with the same hash is a no-op")
    func loadResidentSameHashNoOp() throws {
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("a", "ha", gb: 10),
            residents: [ModelHotSwapResident(id: "a", weightHash: "ha", weightsGb: 9)],
            memory: Self.memory(freeGb: 1))
        let body = try #require(plan.body)
        #expect(body.isNoOp)
        #expect(body.survivors.map(\.id) == ["a"])
        #expect(body.loads.isEmpty)
    }

    @Test("load evicts idle models in LRU order and never a busy or pinned model")
    func loadEvictsLRUOnly() throws {
        let residents = [
            ModelHotSwapResident(id: "newer-idle", weightHash: "n", weightsGb: 30, lastUsedSeq: 9),
            ModelHotSwapResident(id: "busy", weightHash: "b", weightsGb: 5, lastUsedSeq: 1, inFlightRequests: 1),
            ModelHotSwapResident(id: "pinned", weightHash: "p", weightsGb: 5, lastUsedSeq: 0, pinned: true),
            ModelHotSwapResident(id: "oldest-idle", weightHash: "o", weightsGb: 20, lastUsedSeq: 2),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "h", gb: 16),
            residents: residents,
            memory: Self.memory(freeGb: 5))
        let body = try #require(plan.body)
        #expect(body.evictions.map(\.modelID) == ["oldest-idle"])
        #expect(body.survivors.map(\.id) == ["busy", "newer-idle", "pinned"])
        #expect(body.steps == [
            .retire(modelID: "oldest-idle", reason: .eviction),
            .load(modelID: "new", reason: .coldLoad),
        ])
    }

    @Test("load evicts several models in LRU order when one is not enough")
    func loadEvictsMultipleLRU() throws {
        let residents = [
            ModelHotSwapResident(id: "one", weightHash: "1", weightsGb: 10, lastUsedSeq: 1),
            ModelHotSwapResident(id: "two", weightHash: "2", weightsGb: 10, lastUsedSeq: 2),
            ModelHotSwapResident(id: "three", weightHash: "3", weightsGb: 10, lastUsedSeq: 3),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "h", gb: 16),
            residents: residents,
            memory: Self.memory(freeGb: 2))
        let body = try #require(plan.body)
        #expect(body.evictions.map(\.modelID) == ["one", "two"])
        #expect(body.survivors.map(\.id) == ["three"])
    }

    @Test("load refuses without evicting when even all idle models cannot reach the requirement")
    func loadRefusesBeforeEvicting() {
        let residents = [
            ModelHotSwapResident(id: "idle", weightHash: "i", weightsGb: 10, lastUsedSeq: 1),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "h", gb: 30),
            residents: residents,
            memory: Self.memory(freeGb: 1, cacheGb: 2))
        guard case .insufficientMemory(let modelID, let available, let required, let reclaimable)? = plan.refusal else {
            Issue.record("expected insufficientMemory, got \(String(describing: plan.refusal))")
            return
        }
        #expect(modelID == "new")
        #expect(abs(available - 1) < 0.0001)
        #expect(abs(required - 32) < 0.0001)
        #expect(abs(reclaimable - 12) < 0.0001)
        #expect(plan.body == nil)
    }

    @Test("load with eviction disabled refuses before naming a victim")
    func loadEvictionDisabledRefuses() {
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "h", gb: 10),
            residents: [ModelHotSwapResident(id: "idle", weightHash: "i", weightsGb: 20, lastUsedSeq: 1)],
            memory: Self.memory(freeGb: 2),
            allowEviction: false)
        guard case .evictionDisabled(let modelID, _, _)? = plan.refusal else {
            Issue.record("expected evictionDisabled, got \(String(describing: plan.refusal))")
            return
        }
        #expect(modelID == "new")
    }

    @Test("load with eviction disabled releases reclaimable cache before refusing")
    func loadEvictionDisabledUsesCache() throws {
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "h", gb: 10),
            residents: [],
            memory: Self.memory(freeGb: 5, cacheGb: 8),
            allowEviction: false)
        let body = try #require(plan.body)
        #expect(body.evictions.isEmpty)
        #expect(body.steps == [
            .releaseReclaimable,
            .load(modelID: "new", reason: .coldLoad),
        ])
    }

    @Test("load respects the slot cap by evicting the LRU idle resident")
    func loadSlotCapEvictsIdle() throws {
        let residents = [
            ModelHotSwapResident(id: "old", weightHash: "o", weightsGb: 1, lastUsedSeq: 1),
            ModelHotSwapResident(id: "new", weightHash: "n", weightsGb: 1, lastUsedSeq: 2),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("third", "t", gb: 1),
            residents: residents,
            memory: Self.memory(freeGb: 50), maxSlots: 2)
        let body = try #require(plan.body)
        #expect(body.evictions.map(\.modelID) == ["old"])
        #expect(body.steps == [
            .retire(modelID: "old", reason: .eviction),
            .load(modelID: "third", reason: .coldLoad),
        ])
    }

    @Test("load refuses when the slot cap needs eviction and no resident is evictable")
    func loadSlotCapRefusesWithBusyResidents() {
        let residents = [
            ModelHotSwapResident(id: "busy", weightHash: "b", weightsGb: 1, inFlightRequests: 1),
            ModelHotSwapResident(id: "pinned", weightHash: "p", weightsGb: 1, pinned: true),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("third", "t", gb: 1),
            residents: residents,
            memory: Self.memory(freeGb: 50), maxSlots: 2)
        guard case .slotLimit(let modelID, let limit, let count)? = plan.refusal else {
            Issue.record("expected slotLimit, got \(String(describing: plan.refusal))")
            return
        }
        #expect(modelID == "third")
        #expect(limit == 2)
        #expect(count == 2)
    }

    // MARK: - Hot-swap planning

    @Test("same-ID revision swap retires old first and loads the new build after")
    func sameIDRevisionSwapRetireFirst() throws {
        let old = ModelHotSwapResident(id: "a", weightHash: "old", weightsGb: 40)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("a", "new", gb: 20),
            residents: [old], memory: Self.memory(freeGb: 5))
        let body = try #require(plan.body)
        #expect(!body.zeroGap)
        #expect(body.retirements.map(\.modelID) == ["a"])
        #expect(body.retirements.first?.reason == .weightHashChanged)
        #expect(body.loads.map(\.model.id) == ["a"])
        #expect(body.loads.first?.reason == .hotSwapReplacement)
        #expect(body.steps == [
            .retire(modelID: "a", reason: .weightHashChanged),
            .load(modelID: "a", reason: .hotSwapReplacement),
        ])
        #expect(body.restoresOnFailure == ["a"])
    }

    @Test("same-ID revision swap refuses before retiring old when the new build cannot fit")
    func sameIDRevisionSwapRefusesBeforeRetire() {
        let old = ModelHotSwapResident(id: "a", weightHash: "old", weightsGb: 10)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("a", "new", gb: 30),
            residents: [old], memory: Self.memory(freeGb: 0))
        guard case .insufficientMemory(let modelID, _, _, let reclaimable)? = plan.refusal else {
            Issue.record("expected insufficientMemory, got \(String(describing: plan.refusal))")
            return
        }
        #expect(modelID == "a")
        #expect(abs(reclaimable - 10) < 0.0001)
        #expect(plan.body == nil)
    }

    @Test("different-ID swap loads the replacement before retiring the old model when memory allows")
    func differentIDZeroGapSwap() throws {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 10),
            residents: [old], memory: Self.memory(freeGb: 20), maxSlots: 2)
        let body = try #require(plan.body)
        #expect(body.zeroGap)
        #expect(body.steps == [
            .load(modelID: "new", reason: .hotSwapReplacement),
            .retire(modelID: "old", reason: .replacedModel),
        ])
        #expect(body.retirements.map(\.modelID) == ["old"])
        #expect(body.retirements.first?.reason == .replacedModel)
    }

    @Test("different-ID swap falls back to retire-first when co-residency cannot fit")
    func differentIDSwapRetireFirstFallback() throws {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 10),
            residents: [old], memory: Self.memory(freeGb: 5), maxSlots: 2)
        let body = try #require(plan.body)
        #expect(!body.zeroGap)
        #expect(body.steps == [
            .retire(modelID: "old", reason: .replacedModel),
            .load(modelID: "new", reason: .hotSwapReplacement),
        ])
    }

    @Test("different-ID swap refuses before retiring old when even retiring it cannot reach the requirement")
    func differentIDSwapRefusesBeforeRetire() {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 40),
            residents: [old], memory: Self.memory(freeGb: 0), maxSlots: 2)
        guard case .insufficientMemory? = plan.refusal else {
            Issue.record("expected insufficientMemory, got \(String(describing: plan.refusal))")
            return
        }
        #expect(plan.body == nil)
    }

    // MARK: - Simulator

    @Test("simulator executes zero-gap swap as load then retire and keeps slots and memory bounded")
    func simulatorZeroGapSwap() {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 10),
            residents: [old], memory: Self.memory(freeGb: 20), maxSlots: 2)
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: [old], advertisedModelIDs: ["old"],
            freeGb: 20, headroomGb: 2, maxSlots: 2))
        #expect(trace.loadedModelIDs == ["new"])
        #expect(trace.retiredModelIDs == ["old"])
        #expect(trace.finalResidentIDs == ["new"])
        #expect(trace.peakResidentCount == 2)
        #expect(abs(trace.freeGb - 20) < 0.0001)
        #expect(!trace.failureInjected)
        #expect(trace.isValid)
    }

    @Test("simulator schedules selection loads on demand instead of materializing every target")
    func simulatorSelectionSchedulesLoads() {
        let residents = [
            ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10),
        ]
        let plan = ModelHotSwapPlanner.planSelection(
            models: [Self.model("a", "ha", gb: 30), Self.model("b", "hb", gb: 30)],
            residents: residents, memory: Self.memory(freeGb: 0))
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: residents, advertisedModelIDs: ["old"],
            freeGb: 0, headroomGb: 2, maxSlots: 3))
        #expect(trace.isValid)
        #expect(trace.retiredModelIDs == ["old"])
        #expect(trace.loadedModelIDs.isEmpty)
        #expect(trace.scheduledModelIDs == ["a", "b"])
        #expect(trace.finalAdvertised == ["a", "b"])
        #expect(trace.finalResidentIDs == [])
        #expect(abs(trace.freeGb - 10) < 0.0001)
    }

    @Test("simulator refusal leaves the residency world untouched")
    func simulatorRefusalUntouched() {
        let residents = [
            ModelHotSwapResident(id: "keep", weightHash: "k", weightsGb: 10),
        ]
        let plan = ModelHotSwapPlanner.planLoad(
            target: Self.model("new", "h", gb: 40),
            residents: residents, memory: Self.memory(freeGb: 1))
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: residents, advertisedModelIDs: ["keep"],
            freeGb: 1, headroomGb: 2, maxSlots: 3))
        #expect(trace.isValid)
        #expect(trace.refusedBeforeMutation)
        #expect(trace.finalResidentIDs == ["keep"])
        #expect(trace.finalAdvertised == ["keep"])
        #expect(abs(trace.freeGb - 1) < 0.0001)
        #expect(trace.retiredModelIDs.isEmpty)
        #expect(trace.loadedModelIDs.isEmpty)
    }

    @Test("simulator rolls back retirements and publication exactly when a step fails")
    func simulatorRollbackRestoresPriorState() throws {
        let residents = [
            ModelHotSwapResident(id: "a", weightHash: "ha", weightsGb: 10),
            ModelHotSwapResident(id: "b", weightHash: "hb", weightsGb: 20),
        ]
        let plan = ModelHotSwapPlanner.planSelection(
            models: [Self.model("c", "hc", gb: 10)],
            residents: residents, memory: Self.memory(freeGb: 5))
        let body = try #require(plan.body)
        #expect(body.steps.count >= 3)
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: residents, advertisedModelIDs: ["a", "b"],
            freeGb: 5, headroomGb: 2, maxSlots: 3, failAtStep: 2))
        #expect(trace.failureInjected)
        #expect(trace.rollbacks == 1)
        #expect(trace.isValid)
        #expect(trace.rolledBackExactly)
        #expect(trace.finalResidentIDs == ["a", "b"])
        #expect(trace.finalAdvertised == ["a", "b"])
        #expect(abs(trace.freeGb - 5) < 0.0001)
        #expect(trace.restoredModelIDs == ["a", "b"] || trace.restoredModelIDs == ["b", "a"])
    }

    @Test("simulator reverses a prepared zero-gap load when failure comes before the old retire")
    func simulatorRollbackRemovesPreparedLoad() {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 10),
            residents: [old], memory: Self.memory(freeGb: 20), maxSlots: 2)
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: [old], advertisedModelIDs: ["old"],
            freeGb: 20, headroomGb: 2, maxSlots: 2, failAtStep: 1))
        #expect(trace.failureInjected)
        #expect(trace.isValid)
        #expect(trace.rolledBackExactly)
        #expect(trace.finalResidentIDs == ["old"])
        #expect(trace.events.contains { $0.kind == .removePreparedLoad && $0.modelID == "new" })
        #expect(abs(trace.freeGb - 20) < 0.0001)
    }

    @Test("planner includes evicted residents in swap restoresOnFailure for zero-gap and retire-first")
    func swapEvictionRestoresOnFailure() throws {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10, lastUsedSeq: 2)
        let other = ModelHotSwapResident(id: "other", weightHash: "hx", weightsGb: 10, lastUsedSeq: 1)
        let zeroGap = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 15),
            residents: [old, other], memory: Self.memory(freeGb: 8, headroomGb: 2))
        let zeroGapBody = try #require(zeroGap.body)
        #expect(zeroGapBody.zeroGap)
        #expect(zeroGapBody.steps == [
            .retire(modelID: "other", reason: .eviction),
            .load(modelID: "new", reason: .hotSwapReplacement),
            .retire(modelID: "old", reason: .replacedModel),
        ])
        #expect(zeroGapBody.retirements.map(\.modelID) == ["other", "old"])
        #expect(zeroGapBody.restoresOnFailure == ["other", "old"])

        let otherBig = ModelHotSwapResident(id: "other", weightHash: "hx", weightsGb: 20, lastUsedSeq: 1)
        let retireFirst = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 20),
            residents: [old, otherBig], memory: Self.memory(freeGb: 0, headroomGb: 2),
            maxSlots: 1)
        let retireFirstBody = try #require(retireFirst.body)
        #expect(!retireFirstBody.zeroGap)
        #expect(retireFirstBody.steps == [
            .retire(modelID: "other", reason: .eviction),
            .retire(modelID: "old", reason: .replacedModel),
            .load(modelID: "new", reason: .hotSwapReplacement),
        ])
        #expect(retireFirstBody.retirements.map(\.modelID) == ["other", "old"])
        #expect(retireFirstBody.restoresOnFailure == ["other", "old"])
    }

    @Test("hot-swap with eviction disabled releases reclaimable cache for same-ID and different-ID")
    func hotSwapEvictionDisabledReleasesCache() throws {
        let old = ModelHotSwapResident(id: "a", weightHash: "old", weightsGb: 10)
        let sameID = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("a", "new", gb: 10),
            residents: [old], memory: Self.memory(freeGb: 0, cacheGb: 5, headroomGb: 2),
            allowEviction: false)
        let sameIDBody = try #require(sameID.body)
        #expect(sameIDBody.evictions.isEmpty)
        #expect(sameIDBody.steps == [
            .releaseReclaimable,
            .retire(modelID: "a", reason: .weightHashChanged),
            .load(modelID: "a", reason: .hotSwapReplacement),
        ])
        #expect(sameIDBody.restoresOnFailure == ["a"])

        let otherOld = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10)
        let differentID = ModelHotSwapPlanner.planHotSwap(
            old: otherOld, target: Self.model("new", "hn", gb: 10),
            residents: [otherOld], memory: Self.memory(freeGb: 0, cacheGb: 5, headroomGb: 2),
            allowEviction: false, maxSlots: 1)
        let differentIDBody = try #require(differentID.body)
        #expect(!differentIDBody.zeroGap)
        #expect(differentIDBody.evictions.isEmpty)
        #expect(differentIDBody.steps == [
            .releaseReclaimable,
            .retire(modelID: "old", reason: .replacedModel),
            .load(modelID: "new", reason: .hotSwapReplacement),
        ])
        #expect(differentIDBody.restoresOnFailure == ["old"])
    }

    @Test("simulator rejects plans that exceed slot or memory bounds")
    func simulatorRejectsUnsafePlans() {
        let existing = ModelHotSwapResident(id: "keep", weightHash: "hk", weightsGb: 5)
        let oversized = ModelHotSwapPlan.planned(ModelHotSwapPlanBody(
            survivors: [existing], retirements: [], evictions: [],
            loads: [ModelHotSwapLoad(model: Self.model("new", "hn", gb: 10), reason: .coldLoad)],
            publishedModelIDs: ["keep", "new"],
            steps: [.load(modelID: "new", reason: .coldLoad)],
            restoresOnFailure: [], zeroGap: false))
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: oversized, residents: [existing], advertisedModelIDs: ["keep"],
            freeGb: 10, headroomGb: 2, maxSlots: 1))
        #expect(!trace.isValid)
        #expect(trace.violations.contains { $0.contains("exceeds maxSlots") })
        #expect(trace.violations.contains { $0.contains("needs 12.0 GB, free 10.0 GB") })
    }

    @Test("simulator flags restoresOnFailure that omits an applied retirement")
    func simulatorDetectsMissingRestore() {
        let resident = ModelHotSwapResident(id: "evicted", weightHash: "he", weightsGb: 10)
        let plan = ModelHotSwapPlan.planned(ModelHotSwapPlanBody(
            survivors: [], retirements: [
                ModelHotSwapRetirement(
                    modelID: "evicted", weightHash: "he", weightsGb: 10, reason: .eviction)
            ], evictions: [], loads: [
                ModelHotSwapLoad(model: Self.model("new", "hn", gb: 5), reason: .coldLoad)
            ], publishedModelIDs: ["new"],
            steps: [
                .retire(modelID: "evicted", reason: .eviction),
                .load(modelID: "new", reason: .coldLoad),
            ],
            restoresOnFailure: [], zeroGap: false))
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: [resident], advertisedModelIDs: ["evicted"],
            freeGb: 0, headroomGb: 2, maxSlots: 2, failAtStep: 1))
        #expect(trace.failureInjected)
        #expect(!trace.isValid)
        #expect(trace.violations.contains {
            $0.contains("restoresOnFailure missing retired resident evicted")
        })
        #expect(trace.finalResidentIDs == ["evicted"])
    }

    @Test("simulator rolls back a zero-gap swap with an evicted resident exactly")
    func simulatorRollbackSwapEviction() {
        let old = ModelHotSwapResident(id: "old", weightHash: "ho", weightsGb: 10, lastUsedSeq: 2)
        let other = ModelHotSwapResident(id: "other", weightHash: "hx", weightsGb: 10, lastUsedSeq: 1)
        let plan = ModelHotSwapPlanner.planHotSwap(
            old: old, target: Self.model("new", "hn", gb: 15),
            residents: [old, other], memory: Self.memory(freeGb: 8, headroomGb: 2))
        let trace = ModelHotSwapSimulator.run(ModelHotSwapSimulationInput(
            plan: plan, residents: [old, other], advertisedModelIDs: ["old", "other"],
            freeGb: 8, headroomGb: 2, maxSlots: 3, failAtStep: 2))
        #expect(trace.failureInjected)
        #expect(trace.isValid)
        #expect(trace.rolledBackExactly)
        #expect(trace.finalResidentIDs == ["old", "other"])
        #expect(trace.restoredModelIDs == ["other"])
    }
}
