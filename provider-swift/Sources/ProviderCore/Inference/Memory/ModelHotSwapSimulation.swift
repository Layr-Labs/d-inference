import Foundation

/// Deterministic offline execution of a `ModelHotSwapPlan` against a fake
/// residency world. No MLX, files or actor state: the trace is the evidence a
/// plan retires in order, only loads after it made room, publishes the target
/// selection and restores the exact prior state when a step fails.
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

    var refusedBeforeMutation: Bool { events.first?.kind == .refused }
    var retiredModelIDs: [String] { events.filter { $0.kind == .retire }.compactMap(\.modelID) }
    var loadedModelIDs: [String] { events.filter { $0.kind == .load }.compactMap(\.modelID) }
    var scheduledModelIDs: [String] { events.filter { $0.kind == .scheduleLoad }.compactMap(\.modelID) }
    var restoredModelIDs: [String] { events.filter { $0.kind == .restore }.compactMap(\.modelID) }
    var finalResidentIDs: [String] { finalResidents.map(\.id).sorted() }
}

struct ModelHotSwapSimulationInput: Sendable {
    let plan: ModelHotSwapPlan
    let residents: [ModelHotSwapResident]
    let advertisedModelIDs: [String]
    let freeGb: Double
    let cacheGb: Double
    let maxSlots: Int
    let failAtStep: Int?

    init(
        plan: ModelHotSwapPlan, residents: [ModelHotSwapResident],
        advertisedModelIDs: [String] = [], freeGb: Double, cacheGb: Double = 0,
        maxSlots: Int = 4, failAtStep: Int? = nil
    ) {
        self.plan = plan
        self.residents = residents
        self.advertisedModelIDs = advertisedModelIDs
        self.freeGb = freeGb
        self.cacheGb = cacheGb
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
        var residents = input.residents
        var advertised = input.advertisedModelIDs
        var freeGb = input.freeGb
        var cacheGb = input.cacheGb
        var nextSeq = (residents.map(\.lastUsedSeq).max() ?? 0) + 1
        var peakResidentCount = residents.count
        var events: [ModelHotSwapSimulationTrace.Event] = []
        var inverses: [Inverse] = []
        var rollbacks = 0
        var failureInjected = false

        guard case .planned(let body) = input.plan else {
            events.append(.init(
                kind: .refused, modelID: nil, detail: input.plan.refusal?.message))
            return ModelHotSwapSimulationTrace(
                events: events, finalResidents: residents.sorted { $0.id < $1.id },
                finalAdvertised: advertised, freeGb: freeGb, cacheGb: cacheGb,
                rollbacks: 0, failureInjected: false, peakResidentCount: peakResidentCount)
        }

        if body.steps.isEmpty {
            events.append(.init(kind: .noOp, modelID: nil, detail: nil))
        } else {
            for (index, step) in body.steps.enumerated() {
                if input.failAtStep == index {
                    failureInjected = true
                    rollbacks = inverses.isEmpty ? 0 : 1
                    events.append(.init(
                        kind: .rollback, modelID: nil,
                        detail: "injected failure before step \(index)"))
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
                        freeGb += resident.weightsGb
                        inverses.append(.restoreResident(resident))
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
                        events.append(.init(
                            kind: .load, modelID: modelID, detail: "missing-load-model"))
                        break
                    }
                    let weightsGb = load.model.estimatedMemoryGb
                    residents.append(ModelHotSwapResident(
                        id: modelID, weightHash: load.model.weightHash,
                        weightsGb: weightsGb, lastUsedSeq: nextSeq))
                    nextSeq += 1
                    freeGb -= weightsGb
                    peakResidentCount = max(peakResidentCount, residents.count)
                    inverses.append(.removeLoaded(
                        modelID: modelID, weightsGb: weightsGb))
                    events.append(.init(
                        kind: .load, modelID: modelID, detail: reason.rawValue))
                case .advertise(let modelIDs):
                    let previous = advertised
                    advertised = modelIDs
                    inverses.append(.restoreAdvertised(previous))
                    events.append(.init(kind: .advertise, modelID: nil, detail: nil))
                }
            }
        }

        return ModelHotSwapSimulationTrace(
            events: events, finalResidents: residents.sorted { $0.id < $1.id },
            finalAdvertised: advertised, freeGb: freeGb, cacheGb: cacheGb,
            rollbacks: rollbacks, failureInjected: failureInjected,
            peakResidentCount: peakResidentCount)
    }
}
