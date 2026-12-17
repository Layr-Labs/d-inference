import Foundation

/// Deterministic offline execution of a `ModelHotSwapPlan` against a fake
/// residency world. No MLX, files or actor state. Beyond replaying plan steps it
/// independently checks slot limits, load headroom/free memory, protected
/// residents, retirement presence and that `restoresOnFailure` covers every
/// resident the rollback actually has to restore.
struct ModelHotSwapSimulationTrace: Sendable, Equatable {
    struct Event: Sendable, Equatable {
        enum Kind: String, Sendable, Equatable {
            case refused
            case noOp
            case releaseReclaimable
            case retire
            case load
            case scheduleLoad
            case advertise
            case rollback
            case restore
            case removePreparedLoad
        }

        let kind: Kind
        let modelID: String?
        let detail: String?
    }

    let events: [Event]
    let finalResidents: [ModelHotSwapResident]
    let finalAdvertised: [String]
    let freeGb: Double
    let cacheGb: Double
    let rollbacks: Int
    let failureInjected: Bool
    let peakResidentCount: Int
    let violations: [String]
    let initialResidents: [ModelHotSwapResident]
    let initialAdvertised: [String]
    let initialFreeGb: Double
    let initialCacheGb: Double

    var refusedBeforeMutation: Bool { events.first?.kind == .refused }
    var retiredModelIDs: [String] { events.filter { $0.kind == .retire }.compactMap(\.modelID) }
    var loadedModelIDs: [String] { events.filter { $0.kind == .load }.compactMap(\.modelID) }
    var scheduledModelIDs: [String] { events.filter { $0.kind == .scheduleLoad }.compactMap(\.modelID) }
    var restoredModelIDs: [String] { events.filter { $0.kind == .restore }.compactMap(\.modelID) }
    var finalResidentIDs: [String] { finalResidents.map(\.id).sorted() }
    var isValid: Bool { violations.isEmpty }

    /// A failed transition is rolled back exactly only when the final residents,
    /// advertisement and memory accounting equal the starting snapshot.
    var rolledBackExactly: Bool {
        guard failureInjected else { return false }
        let epsilon = 0.000_001
        return finalResidents.sorted { $0.id < $1.id }
                == initialResidents.sorted { $0.id < $1.id }
            && finalAdvertised == initialAdvertised
            && freeGb.isFinite && initialFreeGb.isFinite
            && abs(freeGb - initialFreeGb) < epsilon
            && cacheGb.isFinite && initialCacheGb.isFinite
            && abs(cacheGb - initialCacheGb) < epsilon
    }
}

struct ModelHotSwapSimulationInput: Sendable {
    let plan: ModelHotSwapPlan
    let residents: [ModelHotSwapResident]
    let advertisedModelIDs: [String]
    let freeGb: Double
    let cacheGb: Double
    let headroomGb: Double
    let maxSlots: Int
    let failAtStep: Int?

    init(
        plan: ModelHotSwapPlan, residents: [ModelHotSwapResident],
        advertisedModelIDs: [String] = [], freeGb: Double, cacheGb: Double = 0,
        headroomGb: Double = 0, maxSlots: Int = 4, failAtStep: Int? = nil
    ) {
        self.plan = plan
        self.residents = residents
        self.advertisedModelIDs = advertisedModelIDs
        self.freeGb = freeGb
        self.cacheGb = cacheGb
        self.headroomGb = headroomGb
        self.maxSlots = maxSlots
        self.failAtStep = failAtStep
    }
}

enum ModelHotSwapSimulator {
    private enum Inverse {
        case restoreResident(ModelHotSwapResident)
        case removeLoaded(modelID: String, weightsGb: Double)
        case restoreAdvertised([String])
        case restoreCache(Double)
    }

    static func run(_ input: ModelHotSwapSimulationInput) -> ModelHotSwapSimulationTrace {
        let initialResidents = input.residents.sorted { $0.id < $1.id }
        let initialAdvertised = input.advertisedModelIDs
        let initialFreeGb = input.freeGb
        let initialCacheGb = input.cacheGb
        var residents = initialResidents
        var advertised = initialAdvertised
        var freeGb = initialFreeGb
        var cacheGb = initialCacheGb
        var nextSeq = (residents.map(\.lastUsedSeq).max() ?? 0) + 1
        var peakResidentCount = residents.count
        var events: [ModelHotSwapSimulationTrace.Event] = []
        var inverses: [Inverse] = []
        var violations: [String] = []
        var rollbacks = 0
        var failureInjected = false

        func trace() -> ModelHotSwapSimulationTrace {
            ModelHotSwapSimulationTrace(
                events: events, finalResidents: residents.sorted { $0.id < $1.id },
                finalAdvertised: advertised, freeGb: freeGb, cacheGb: cacheGb,
                rollbacks: rollbacks, failureInjected: failureInjected,
                peakResidentCount: peakResidentCount, violations: violations,
                initialResidents: initialResidents, initialAdvertised: initialAdvertised,
                initialFreeGb: initialFreeGb, initialCacheGb: initialCacheGb)
        }

        guard case .planned(let body) = input.plan else {
            events.append(.init(
                kind: .refused, modelID: nil, detail: input.plan.refusal?.message))
            return trace()
        }

        if body.steps.isEmpty {
            events.append(.init(kind: .noOp, modelID: nil, detail: nil))
            return trace()
        }

        var appliedRetiredIDs: [String] = []
        for (index, step) in body.steps.enumerated() {
            if input.failAtStep == index {
                failureInjected = true
                rollbacks = inverses.isEmpty ? 0 : 1
                events.append(.init(
                    kind: .rollback, modelID: nil,
                    detail: "injected failure before step \(index)"))
                let restoreSet = Set(body.restoresOnFailure)
                for inverse in inverses.reversed() {
                    switch inverse {
                    case .restoreResident(let resident):
                        residents.append(resident)
                        residents.sort { $0.id < $1.id }
                        freeGb -= resident.weightsGb
                        events.append(.init(
                            kind: .restore, modelID: resident.id, detail: nil))
                    case .removeLoaded(let modelID, let weightsGb):
                        if let index = residents.firstIndex(where: { $0.id == modelID }) {
                            residents.remove(at: index)
                            freeGb += weightsGb
                        }
                        events.append(.init(
                            kind: .removePreparedLoad, modelID: modelID, detail: nil))
                    case .restoreAdvertised(let modelIDs):
                        advertised = modelIDs
                        events.append(.init(
                            kind: .advertise, modelID: nil, detail: "rollback"))
                    case .restoreCache(let amount):
                        cacheGb += amount
                        freeGb -= amount
                        events.append(.init(
                            kind: .releaseReclaimable, modelID: nil, detail: "rollback"))
                    }
                }
                inverses.removeAll()
                for modelID in appliedRetiredIDs where !restoreSet.contains(modelID) {
                    violations.append(
                        "restoresOnFailure missing retired resident \(modelID)")
                }
                let restored = Set(events.filter { $0.kind == .restore }.compactMap(\.modelID))
                for modelID in appliedRetiredIDs where !restored.contains(modelID) {
                    violations.append("rollback did not restore retired resident \(modelID)")
                }
                break
            }

            switch step {
            case .releaseReclaimable:
                let released = cacheGb
                freeGb += released
                cacheGb = 0
                if released > 0 {
                    inverses.append(.restoreCache(released))
                }
                events.append(.init(
                    kind: .releaseReclaimable, modelID: nil,
                    detail: String(format: "%.2f", released)))
            case .retire(let modelID, let reason):
                if let index = residents.firstIndex(where: { $0.id == modelID }) {
                    let resident = residents.remove(at: index)
                    if reason == .eviction, resident.pinned || resident.inFlightRequests > 0 {
                        violations.append("evicted protected resident \(modelID)")
                    }
                    freeGb += resident.weightsGb
                    inverses.append(.restoreResident(resident))
                    appliedRetiredIDs.append(modelID)
                } else {
                    violations.append("retire missing resident \(modelID)")
                }
                events.append(.init(
                    kind: .retire, modelID: modelID, detail: reason.rawValue))
            case .load(let modelID, let reason):
                if reason == .onDemandSelection {
                    events.append(.init(
                        kind: .scheduleLoad, modelID: modelID, detail: reason.rawValue))
                    break
                }
                guard let load = body.loads.first(where: { $0.model.id == modelID }) else {
                    violations.append("load model \(modelID) missing from plan loads")
                    events.append(.init(
                        kind: .load, modelID: modelID, detail: "missing-load-model"))
                    break
                }
                let weightsGb = load.model.estimatedMemoryGb
                if residents.contains(where: { $0.id == modelID }) {
                    violations.append("load existing resident \(modelID)")
                }
                if residents.count + 1 > input.maxSlots {
                    violations.append(
                        "load \(modelID) exceeds maxSlots \(input.maxSlots) (resident \(residents.count))")
                }
                let required = weightsGb + max(0, input.headroomGb)
                if !freeGb.isFinite || freeGb + 0.000_001 < required {
                    violations.append(
                        "load \(modelID) needs \(required) GB, free \(freeGb) GB")
                }
                residents.append(ModelHotSwapResident(
                    id: modelID, weightHash: load.model.weightHash,
                    weightsGb: weightsGb, lastUsedSeq: nextSeq))
                nextSeq += 1
                freeGb -= weightsGb
                peakResidentCount = max(peakResidentCount, residents.count)
                inverses.append(.removeLoaded(modelID: modelID, weightsGb: weightsGb))
                events.append(.init(
                    kind: .load, modelID: modelID, detail: reason.rawValue))
            case .advertise(let modelIDs):
                let previous = advertised
                advertised = modelIDs
                inverses.append(.restoreAdvertised(previous))
                events.append(.init(kind: .advertise, modelID: nil, detail: nil))
            }
        }

        if residents.count > input.maxSlots {
            violations.append(
                "resident count \(residents.count) exceeds maxSlots \(input.maxSlots)")
        }
        if !freeGb.isFinite || freeGb < -0.000_001 {
            violations.append("free memory went negative: \(freeGb) GB")
        }
        if !cacheGb.isFinite || cacheGb < 0 {
            violations.append("cache accounting invalid: \(cacheGb) GB")
        }
        return trace()
    }
}
