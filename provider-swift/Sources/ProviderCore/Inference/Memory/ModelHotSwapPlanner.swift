import Foundation

/// Default-on switch for the model load/unload/hot-swap planner and transactional
/// selection path. Setting `0`, `off`, `false`, or `no` (trimmed,
/// case-insensitive) restores the parent code path byte for byte.
enum ModelHotSwapSwitch {
    static let environmentKey = "DARKBLOOM_MODEL_HOTSWAP_ARCH"
    private static let offWords: Set<String> = ["0", "off", "false", "no"]

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !offWords.contains(raw)
    }
}

/// One model the operator selected to serve. `estimatedMemoryGb` is the
/// scanner's padded load estimate, the same figure `ModelLoadAdmission` uses.
struct ModelHotSwapModel: Sendable, Equatable {
    let id: String
    let weightHash: String?
    let estimatedMemoryGb: Double

    init(id: String, weightHash: String? = nil, estimatedMemoryGb: Double) {
        self.id = id
        self.weightHash = weightHash
        self.estimatedMemoryGb = estimatedMemoryGb
    }
}

/// One resident slot in memory. `weightsGb` is the measured resident weight
/// footprint (`SlotSizingSnapshot.weightsBytes`), the memory an unload hands
/// back. `lastUsedSeq` is a monotonic LRU ordering: smaller is older.
struct ModelHotSwapResident: Sendable, Equatable {
    let id: String
    let weightHash: String?
    let weightsGb: Double
    let lastUsedSeq: UInt64
    let inFlightRequests: Int
    let pinned: Bool

    init(
        id: String, weightHash: String? = nil, weightsGb: Double,
        lastUsedSeq: UInt64 = 0, inFlightRequests: Int = 0, pinned: Bool = false
    ) {
        self.id = id
        self.weightHash = weightHash
        self.weightsGb = weightsGb
        self.lastUsedSeq = lastUsedSeq
        self.inFlightRequests = inFlightRequests
        self.pinned = pinned
    }

    var isEvictable: Bool { !pinned && inFlightRequests <= 0 }
}

/// The memory observation a plan is made against. Field arithmetic delegates to
/// `ModelLoadAdmission` so the planner and the runtime load gate cannot drift.
struct ModelHotSwapMemory: Sendable, Equatable {
    let totalBytes: UInt64
    let systemAvailableBytes: UInt64
    let gpuActiveBytes: UInt64
    let gpuCacheBytes: UInt64
    let reserveBytes: UInt64
    let outstandingReservationBytes: UInt64
    let headroomGb: Double
    /// MLX's buffer pool, RAM-only prefix tier and retained KV segments, the
    /// non-slot memory `evictUntilAvailable` releases before evicting a model.
    let reclaimableCacheGb: Double

    static let gibibyte: Double = 1024 * 1024 * 1024

    init(
        totalBytes: UInt64, reserveBytes: UInt64, headroomGb: Double,
        systemAvailableBytes: UInt64 = .max, gpuActiveBytes: UInt64 = 0,
        gpuCacheBytes: UInt64 = 0, outstandingReservationBytes: UInt64 = 0,
        reclaimableCacheGb: Double = 0
    ) {
        self.totalBytes = totalBytes
        self.reserveBytes = reserveBytes
        self.headroomGb = headroomGb
        self.systemAvailableBytes = systemAvailableBytes
        self.gpuActiveBytes = gpuActiveBytes
        self.gpuCacheBytes = gpuCacheBytes
        self.outstandingReservationBytes = outstandingReservationBytes
        self.reclaimableCacheGb = reclaimableCacheGb
    }

    /// The model-size ceiling under the unified-memory cap: physical memory
    /// minus the load reserve, matching `ProviderLoop+ModelSwitch`.
    var physicalLimitGb: Double {
        let held = min(totalBytes, reserveBytes)
        let usable = totalBytes > held ? totalBytes - held : 0
        return Double(usable) / Self.gibibyte
    }

    func availableGb() -> Double {
        ModelLoadAdmission.freeForLoadGb(
            totalBytes: totalBytes,
            systemAvailableBytes: systemAvailableBytes,
            gpuActiveBytes: gpuActiveBytes,
            gpuCacheBytes: gpuCacheBytes,
            reserveBytes: reserveBytes,
            outstandingReservationBytes: outstandingReservationBytes)
    }

    /// Selection planning only needs the physical cap and headroom; other
    /// samples are unused and stay at their conservative defaults.
    static func selection(totalBytes: UInt64, reserveBytes: UInt64, headroomGb: Double) -> ModelHotSwapMemory {
        ModelHotSwapMemory(totalBytes: totalBytes, reserveBytes: reserveBytes, headroomGb: headroomGb)
    }
}

enum ModelHotSwapRefusal: Sendable, Equatable {
    case invalidInput(String)
    case exceedsMemoryCap(modelID: String, requiredGb: Double, limitGb: Double)
    case evictionDisabled(modelID: String, availableGb: Double, requiredGb: Double)
    case insufficientMemory(modelID: String, availableGb: Double, requiredGb: Double, reclaimableGb: Double)
    case slotLimit(modelID: String, limit: Int, residentCount: Int)

    var message: String {
        switch self {
        case .invalidInput(let detail):
            return detail
        case .exceedsMemoryCap(let modelID, let requiredGb, let limitGb):
            return String(
                format: "Model '%@' cannot fit this Mac's memory cap with activation and KV headroom (%.2f GB required, %.2f GB usable).",
                modelID, requiredGb, limitGb)
        case .evictionDisabled(let modelID, let availableGb, let requiredGb):
            return String(
                format: "Insufficient memory (%.1f GB free, need %.1f GB) to load '%@' without evicting resident models.",
                availableGb, requiredGb, modelID)
        case .insufficientMemory(let modelID, let availableGb, let requiredGb, let reclaimableGb):
            return String(
                format: "Insufficient memory (%.1f GB free, need %.1f GB) for '%@' even after evicting every idle model (%.1f GB reclaimable) — refusing without evicting.",
                availableGb, requiredGb, modelID, reclaimableGb)
        case .slotLimit(let modelID, let limit, let residentCount):
            return "Model '\(modelID)' cannot load: resident model slots are full (\(residentCount) resident, limit \(limit))."
        }
    }
}

enum ModelHotSwapRetireReason: String, Sendable, Equatable {
    case removedFromSelection
    case weightHashChanged
    case replacedModel
    case eviction
}

enum ModelHotSwapLoadReason: String, Sendable, Equatable {
    case onDemandSelection
    case coldLoad
    case hotSwapReplacement
}

struct ModelHotSwapRetirement: Sendable, Equatable {
    let modelID: String
    let weightHash: String?
    let weightsGb: Double
    let reason: ModelHotSwapRetireReason
}

struct ModelHotSwapEviction: Sendable, Equatable {
    let modelID: String
    let weightsGb: Double
    let lastUsedSeq: UInt64
}

struct ModelHotSwapLoad: Sendable, Equatable {
    let model: ModelHotSwapModel
    let reason: ModelHotSwapLoadReason
}

enum ModelHotSwapStep: Sendable, Equatable {
    case releaseReclaimable
    case retire(modelID: String, reason: ModelHotSwapRetireReason)
    case load(modelID: String, reason: ModelHotSwapLoadReason)
    case advertise(modelIDs: [String])
}

struct ModelHotSwapPlanBody: Sendable, Equatable {
    let survivors: [ModelHotSwapResident]
    let retirements: [ModelHotSwapRetirement]
    let evictions: [ModelHotSwapEviction]
    let loads: [ModelHotSwapLoad]
    let publishedModelIDs: [String]?
    let steps: [ModelHotSwapStep]
    /// Previously resident models the transaction must restore when execution
    /// fails before publishing the new selection.
    let restoresOnFailure: [String]
    /// A different-ID replacement can load the new model before retiring the
    /// old one. Same-ID revisions cannot share a slot key and always retire
    /// first.
    let zeroGap: Bool

    var needsLoad: [String] { loads.map(\.model.id) }
    var isNoOp: Bool { steps.isEmpty }
}

enum ModelHotSwapPlan: Sendable, Equatable {
    case refused(ModelHotSwapRefusal)
    case planned(ModelHotSwapPlanBody)

    var body: ModelHotSwapPlanBody? {
        guard case .planned(let body) = self else { return nil }
        return body
    }

    var refusal: ModelHotSwapRefusal? {
        guard case .refused(let refusal) = self else { return nil }
        return refusal
    }
}

/// Pure planner for provider model selection, load admission and single-model
/// hot-swap. No MLX, file access or actor state: every decision is a function
/// of the passed observation, so the same rules run in the provider and in the
/// offline simulator.
enum ModelHotSwapPlanner {
    static func planSelection(
        models: [ModelHotSwapModel], residents: [ModelHotSwapResident], memory: ModelHotSwapMemory
    ) -> ModelHotSwapPlan {
        if let refusal = validate(memory: memory) { return .refused(refusal) }
        if let refusal = validate(models: models) { return .refused(refusal) }
        if let refusal = validate(residents: residents) { return .refused(refusal) }
        for model in models {
            if let refusal = capRefusal(for: model, memory: memory) { return .refused(refusal) }
        }

        let targets = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })
        var survivors: [ModelHotSwapResident] = []
        var retirements: [ModelHotSwapRetirement] = []
        for resident in residents.sorted(by: { $0.id < $1.id }) {
            guard let target = targets[resident.id] else {
                retirements.append(ModelHotSwapRetirement(
                    modelID: resident.id, weightHash: resident.weightHash,
                    weightsGb: resident.weightsGb, reason: .removedFromSelection))
                continue
            }
            if hashesMatch(target.weightHash, resident.weightHash) {
                survivors.append(resident)
            } else {
                retirements.append(ModelHotSwapRetirement(
                    modelID: resident.id, weightHash: resident.weightHash,
                    weightsGb: resident.weightsGb, reason: .weightHashChanged))
            }
        }
        // Free the largest resident footprints first; the identifier breaks
        // ties so identical inputs always produce the same journal.
        retirements.sort { lhs, rhs in
            lhs.weightsGb != rhs.weightsGb
                ? lhs.weightsGb > rhs.weightsGb
                : lhs.modelID < rhs.modelID
        }
        let survivorIDs = Set(survivors.map(\.id))
        let loads = models
            .filter { !survivorIDs.contains($0.id) }
            .map { ModelHotSwapLoad(model: $0, reason: .onDemandSelection) }
        var steps: [ModelHotSwapStep] = retirements.map {
            .retire(modelID: $0.modelID, reason: $0.reason)
        }
        steps.append(.advertise(modelIDs: models.map(\.id)))
        steps.append(contentsOf: loads.map {
            .load(modelID: $0.model.id, reason: $0.reason)
        })
        return .planned(ModelHotSwapPlanBody(
            survivors: survivors,
            retirements: retirements,
            evictions: [],
            loads: loads,
            publishedModelIDs: models.map(\.id),
            steps: steps,
            restoresOnFailure: retirements.map(\.modelID),
            zeroGap: false))
    }

    /// Plan loading `target` from the current residents. A resident target with
    /// the same weight hash is a no-op; a different hash is a same-ID swap.
    /// Eviction is LRU over idle, unpinned residents only, and feasibility is
    /// checked against every possible idle eviction plus reclaimable cache
    /// before the plan may name a single victim.
    static func planLoad(
        target: ModelHotSwapModel, residents: [ModelHotSwapResident], memory: ModelHotSwapMemory,
        allowEviction: Bool = true, maxSlots: Int? = nil
    ) -> ModelHotSwapPlan {
        if let refusal = validate(memory: memory) { return .refused(refusal) }
        if let refusal = validate(model: target) { return .refused(refusal) }
        if let refusal = validate(residents: residents) { return .refused(refusal) }
        if let maxSlots, maxSlots < 1 {
            return .refused(.invalidInput("Model slot limit must be at least 1."))
        }
        if let existing = residents.first(where: { $0.id == target.id }) {
            if hashesMatch(target.weightHash, existing.weightHash) {
                return .planned(ModelHotSwapPlanBody(
                    survivors: residents.sorted(by: { $0.id < $1.id }),
                    retirements: [], evictions: [], loads: [], publishedModelIDs: nil,
                    steps: [], restoresOnFailure: [], zeroGap: false))
            }
            return planHotSwap(
                old: existing, target: target, residents: residents, memory: memory,
                allowEviction: allowEviction, maxSlots: maxSlots)
        }
        if let refusal = capRefusal(for: target, memory: memory) { return .refused(refusal) }

        let available = memory.availableGb()
        let required = requiredGb(for: target, memory: memory)
        guard available.isFinite, required.isFinite else {
            return .refused(.invalidInput("Memory samples must be finite."))
        }
        let cache = max(0, memory.reclaimableCacheGb)
        let evictable = sortedForLRU(residents.filter(\.isEvictable))
        let slotEvictions = max(0, residents.count + 1 - (maxSlots ?? Int.max))
        let coldLoad = ModelHotSwapLoad(model: target, reason: .coldLoad)

        if available >= required, slotEvictions == 0 {
            return .planned(ModelHotSwapPlanBody(
                survivors: residents.sorted(by: { $0.id < $1.id }),
                retirements: [], evictions: [], loads: [coldLoad], publishedModelIDs: nil,
                steps: [.load(modelID: target.id, reason: .coldLoad)],
                restoresOnFailure: [], zeroGap: false))
        }
        if !allowEviction {
            if slotEvictions > 0 {
                return .refused(.slotLimit(
                    modelID: target.id, limit: maxSlots ?? residents.count + 1,
                    residentCount: residents.count))
            }
            guard available + cache >= required else {
                return .refused(.evictionDisabled(
                    modelID: target.id, availableGb: available, requiredGb: required))
            }
            return .planned(ModelHotSwapPlanBody(
                survivors: residents.sorted(by: { $0.id < $1.id }),
                retirements: [], evictions: [], loads: [coldLoad], publishedModelIDs: nil,
                steps: [.releaseReclaimable, .load(modelID: target.id, reason: .coldLoad)],
                restoresOnFailure: [], zeroGap: false))
        }

        let reclaimable = cache + evictable.reduce(0) { $0 + max(0, $1.weightsGb) }
        guard ModelLoadAdmission.evictionCanReach(
            availableGb: available, reclaimableGb: reclaimable, requiredGb: required)
        else {
            return .refused(.insufficientMemory(
                modelID: target.id, availableGb: available, requiredGb: required,
                reclaimableGb: reclaimable))
        }
        guard slotEvictions <= evictable.count else {
            return .refused(.slotLimit(
                modelID: target.id, limit: maxSlots ?? residents.count + 1,
                residentCount: residents.count))
        }
        guard let selected = selectEvictions(
            from: evictable, availableWithBase: available + cache,
            required: required, minimumCount: slotEvictions)
        else {
            return .refused(.insufficientMemory(
                modelID: target.id, availableGb: available, requiredGb: required,
                reclaimableGb: reclaimable))
        }
        let selectedIDs = Set(selected.map(\.id))
        var steps: [ModelHotSwapStep] = []
        if available < required, cache > 0 { steps.append(.releaseReclaimable) }
        steps.append(contentsOf: selected.map {
            .retire(modelID: $0.id, reason: .eviction)
        })
        steps.append(.load(modelID: target.id, reason: .coldLoad))
        return .planned(ModelHotSwapPlanBody(
            survivors: residents
                .filter { !selectedIDs.contains($0.id) }
                .sorted(by: { $0.id < $1.id }),
            retirements: selected.map {
                ModelHotSwapRetirement(
                    modelID: $0.id, weightHash: $0.weightHash,
                    weightsGb: $0.weightsGb, reason: .eviction)
            },
            evictions: selected.map {
                ModelHotSwapEviction(
                    modelID: $0.id, weightsGb: $0.weightsGb, lastUsedSeq: $0.lastUsedSeq)
            },
            loads: [coldLoad],
            publishedModelIDs: nil,
            steps: steps,
            restoresOnFailure: selected.map(\.id),
            zeroGap: false))
    }

    /// Plan replacing `old` with `target`. The same identifier cannot occupy two
    /// slots, so it retires first and checks that the box can fit the new build
    /// afterwards before naming the retire. A different identifier uses a
    /// zero-gap swap (load new, then retire old) when slot and memory headroom
    /// allow it, and the retire-first fallback otherwise.
    static func planHotSwap(
        old: ModelHotSwapResident, target: ModelHotSwapModel,
        residents: [ModelHotSwapResident], memory: ModelHotSwapMemory,
        allowEviction: Bool = true, maxSlots: Int? = nil
    ) -> ModelHotSwapPlan {
        if let refusal = validate(memory: memory) { return .refused(refusal) }
        if let refusal = validate(model: target) { return .refused(refusal) }
        if let refusal = validate(residents: residents) { return .refused(refusal) }
        if let maxSlots, maxSlots < 1 {
            return .refused(.invalidInput("Model slot limit must be at least 1."))
        }
        guard old.weightsGb.isFinite, old.weightsGb >= 0,
              !old.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .refused(.invalidInput("Hot-swap old model has an invalid footprint."))
        }
        guard residents.contains(where: { $0.id == old.id }) else {
            return .refused(.invalidInput("Hot-swap old model '\(old.id)' is not resident."))
        }
        if old.id == target.id, hashesMatch(old.weightHash, target.weightHash) {
            return .planned(ModelHotSwapPlanBody(
                survivors: residents.sorted(by: { $0.id < $1.id }),
                retirements: [], evictions: [], loads: [], publishedModelIDs: nil,
                steps: [], restoresOnFailure: [], zeroGap: false))
        }
        if let refusal = capRefusal(for: target, memory: memory) { return .refused(refusal) }

        let available = memory.availableGb()
        let required = requiredGb(for: target, memory: memory)
        guard available.isFinite, required.isFinite else {
            return .refused(.invalidInput("Memory samples must be finite."))
        }
        let cache = max(0, memory.reclaimableCacheGb)
        let sameID = old.id == target.id
        let others = residents.filter { $0.id != old.id }
        let evictableOthers = sortedForLRU(others.filter(\.isEvictable))
        let replacementLoad = ModelHotSwapLoad(model: target, reason: .hotSwapReplacement)
        let oldRetireReason: ModelHotSwapRetireReason = sameID ? .weightHashChanged : .replacedModel
        let oldRetirement = ModelHotSwapRetirement(
            modelID: old.id, weightHash: old.weightHash,
            weightsGb: old.weightsGb, reason: oldRetireReason)

        if !sameID {
            let concurrentSlotEvictions = max(0, residents.count + 1 - (maxSlots ?? Int.max))
            let concurrentEvictable = allowEviction ? evictableOthers : []
            let concurrentReclaimable = cache + concurrentEvictable.reduce(0) {
                $0 + max(0, $1.weightsGb)
            }
            let concurrentFeasible = ModelLoadAdmission.evictionCanReach(
                availableGb: available, reclaimableGb: concurrentReclaimable,
                requiredGb: required)
                && concurrentSlotEvictions <= concurrentEvictable.count
            if concurrentFeasible,
               let selected = selectEvictions(
                   from: concurrentEvictable, availableWithBase: available + cache,
                   required: required, minimumCount: concurrentSlotEvictions)
            {
                let selectedIDs = Set(selected.map(\.id))
                var steps: [ModelHotSwapStep] = []
                if available < required, cache > 0 { steps.append(.releaseReclaimable) }
                steps.append(contentsOf: selected.map {
                    .retire(modelID: $0.id, reason: .eviction)
                })
                steps.append(.load(modelID: target.id, reason: .hotSwapReplacement))
                steps.append(.retire(modelID: old.id, reason: oldRetireReason))
                return .planned(ModelHotSwapPlanBody(
                    survivors: others
                        .filter { !selectedIDs.contains($0.id) }
                        .sorted(by: { $0.id < $1.id }),
                    retirements: selected.map {
                        ModelHotSwapRetirement(
                            modelID: $0.id, weightHash: $0.weightHash,
                            weightsGb: $0.weightsGb, reason: .eviction)
                    } + [oldRetirement],
                    evictions: selected.map {
                        ModelHotSwapEviction(
                            modelID: $0.id, weightsGb: $0.weightsGb,
                            lastUsedSeq: $0.lastUsedSeq)
                    },
                    loads: [replacementLoad],
                    publishedModelIDs: nil,
                    steps: steps,
                    restoresOnFailure: selected.map(\.id) + [old.id],
                    zeroGap: true))
            }
        }

        let retireFirstEvictions = max(0, residents.count - (maxSlots ?? Int.max))
        let retireFirstEvictable = allowEviction ? evictableOthers : []
        let reclaimable = max(0, old.weightsGb) + cache + retireFirstEvictable.reduce(0) {
            $0 + max(0, $1.weightsGb)
        }
        guard ModelLoadAdmission.evictionCanReach(
            availableGb: available, reclaimableGb: reclaimable, requiredGb: required)
        else {
            return .refused(.insufficientMemory(
                modelID: target.id, availableGb: available, requiredGb: required,
                reclaimableGb: reclaimable))
        }
        guard allowEviction else {
            if retireFirstEvictions > 0 {
                return .refused(.slotLimit(
                    modelID: target.id, limit: maxSlots ?? residents.count,
                    residentCount: residents.count))
            }
            var steps: [ModelHotSwapStep] = []
            if cache > 0, available + max(0, old.weightsGb) < required {
                steps.append(.releaseReclaimable)
            }
            steps.append(.retire(modelID: old.id, reason: oldRetireReason))
            steps.append(.load(modelID: target.id, reason: .hotSwapReplacement))
            return .planned(ModelHotSwapPlanBody(
                survivors: others.sorted(by: { $0.id < $1.id }),
                retirements: [oldRetirement], evictions: [], loads: [replacementLoad],
                publishedModelIDs: nil, steps: steps,
                restoresOnFailure: [old.id], zeroGap: false))
        }
        guard retireFirstEvictions <= retireFirstEvictable.count else {
            return .refused(.slotLimit(
                modelID: target.id, limit: maxSlots ?? residents.count,
                residentCount: residents.count))
        }
        guard let selected = selectEvictions(
            from: retireFirstEvictable,
            availableWithBase: available + cache + max(0, old.weightsGb),
            required: required, minimumCount: retireFirstEvictions)
        else {
            return .refused(.insufficientMemory(
                modelID: target.id, availableGb: available, requiredGb: required,
                reclaimableGb: reclaimable))
        }
        let selectedIDs = Set(selected.map(\.id))
        var steps: [ModelHotSwapStep] = []
        if available < required, cache > 0 { steps.append(.releaseReclaimable) }
        steps.append(contentsOf: selected.map {
            .retire(modelID: $0.id, reason: .eviction)
        })
        steps.append(.retire(modelID: old.id, reason: oldRetireReason))
        steps.append(.load(modelID: target.id, reason: .hotSwapReplacement))
        return .planned(ModelHotSwapPlanBody(
            survivors: others
                .filter { !selectedIDs.contains($0.id) }
                .sorted(by: { $0.id < $1.id }),
            retirements: selected.map {
                ModelHotSwapRetirement(
                    modelID: $0.id, weightHash: $0.weightHash,
                    weightsGb: $0.weightsGb, reason: .eviction)
            } + [oldRetirement],
            evictions: selected.map {
                ModelHotSwapEviction(
                    modelID: $0.id, weightsGb: $0.weightsGb, lastUsedSeq: $0.lastUsedSeq)
            },
            loads: [replacementLoad],
            publishedModelIDs: nil,
            steps: steps,
            restoresOnFailure: selected.map(\.id) + [old.id],
            zeroGap: false))
    }

    // MARK: - Shared arithmetic

    private static func sortedForLRU(_ residents: [ModelHotSwapResident]) -> [ModelHotSwapResident] {
        residents.sorted { lhs, rhs in
            lhs.lastUsedSeq != rhs.lastUsedSeq
                ? lhs.lastUsedSeq < rhs.lastUsedSeq
                : lhs.id < rhs.id
        }
    }

    private static func selectEvictions(
        from evictable: [ModelHotSwapResident], availableWithBase: Double,
        required: Double, minimumCount: Int
    ) -> [ModelHotSwapResident]? {
        var selected: [ModelHotSwapResident] = []
        var running = availableWithBase
        for resident in evictable {
            if running >= required, selected.count >= minimumCount { break }
            selected.append(resident)
            running += max(0, resident.weightsGb)
        }
        guard running >= required, selected.count >= minimumCount else { return nil }
        return selected
    }

    private static func requiredGb(for model: ModelHotSwapModel, memory: ModelHotSwapMemory) -> Double {
        ModelLoadAdmission.requiredToLoadGb(
            weightsGb: model.estimatedMemoryGb, headroomGb: memory.headroomGb)
    }

    private static func capRefusal(for model: ModelHotSwapModel, memory: ModelHotSwapMemory) -> ModelHotSwapRefusal? {
        let required = requiredGb(for: model, memory: memory)
        let limit = memory.physicalLimitGb
        guard required.isFinite, required <= limit else {
            return .exceedsMemoryCap(modelID: model.id, requiredGb: required, limitGb: limit)
        }
        return nil
    }

    private static func hashesMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs, !lhs.isEmpty, !rhs.isEmpty else { return false }
        return lhs == rhs
    }

    private static func validate(memory: ModelHotSwapMemory) -> ModelHotSwapRefusal? {
        guard memory.headroomGb.isFinite, memory.headroomGb >= 0 else {
            return .invalidInput("Load headroom must be a finite nonnegative number.")
        }
        guard memory.reclaimableCacheGb.isFinite, memory.reclaimableCacheGb >= 0 else {
            return .invalidInput("Reclaimable cache must be a finite nonnegative number.")
        }
        return nil
    }

    private static func validate(model: ModelHotSwapModel) -> ModelHotSwapRefusal? {
        guard !model.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidInput("Model identifier must not be empty.")
        }
        guard model.estimatedMemoryGb.isFinite, model.estimatedMemoryGb > 0 else {
            return .invalidInput("Model '\(model.id)' has no valid load estimate.")
        }
        if let hash = model.weightHash,
           hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return .invalidInput("Model '\(model.id)' has an empty weight hash.")
        }
        return nil
    }

    private static func validate(models: [ModelHotSwapModel]) -> ModelHotSwapRefusal? {
        guard !models.isEmpty else {
            return .invalidInput("Select at least one model.")
        }
        var seen = Set<String>()
        for model in models {
            if let refusal = validate(model: model) { return refusal }
            guard seen.insert(model.id).inserted else {
                return .invalidInput("Duplicate model '\(model.id)' in selection.")
            }
        }
        return nil
    }

    private static func validate(residents: [ModelHotSwapResident]) -> ModelHotSwapRefusal? {
        var seen = Set<String>()
        for resident in residents {
            guard !resident.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalidInput("Resident model identifier must not be empty.")
            }
            guard resident.weightsGb.isFinite, resident.weightsGb >= 0 else {
                return .invalidInput("Resident model '\(resident.id)' has an invalid footprint.")
            }
            guard resident.inFlightRequests >= 0 else {
                return .invalidInput("Resident model '\(resident.id)' has a negative request count.")
            }
            guard seen.insert(resident.id).inserted else {
                return .invalidInput("Duplicate resident model '\(resident.id)'.")
            }
        }
        return nil
    }
}
