// Copyright © 2026 Eigen Labs.

import Foundation
import Logging
import ProviderCoreFoundation

/// Qwen4-35B-A3B on the Darkbloom network: which Macs offer it and how many
/// network requests each serves at once. NETWORK serving only: a request that
/// reaches this Mac's own local API is never limited by anything here.
///
/// The tier and ceiling use the provider-authored model types `qwen4_moe`
/// and `qwen4_moe_text`. Release network serving withholds Flash-Next.
///
/// - Tier gate: the model is advertised to the coordinator only from an M5 Max
///   or M5 Ultra with 96 GB or more (`hw.memsize / 2^30`, an integer). An
///   unknown chip does not qualify. It applies to every model list this Mac
///   sends (registration, `models_update`, `models_replace`), loaded or not.
/// - Ceiling: 2 network requests at once on an M5 Max, 4 on an M5 Ultra, PER
///   MAC across every Qwen4-type model it serves (two Qwen4 builds share it).
///   Each Qwen4 row of the heartbeat advertises at most its own network
///   requests plus the Mac's shared slots left, and the coordinator edge
///   refuses any request past the per-Mac total (`EdgeCounter`).
///
/// The coordinator enforces the same gate and ceiling only once its own
/// change is deployed; until then these bind unmodified providers only. No
/// switch here loosens either: `DARKBLOOM_QWEN4_CHIP_TIERS` only narrows the
/// tiers and `DARKBLOOM_QWEN4_TIER_CONCURRENCY` only lowers the ceiling.
/// Both are read once per process; the LaunchAgent forwards them.
public enum Qwen4NetworkPolicy {
    static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    static let minimumMemoryGb: UInt64 = 96
    static let logger = Logging.Logger(label: "darkbloom.Qwen4NetworkPolicy")

    static func governs(modelType: String?) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return modelTypes.contains(type)
    }

    // MARK: - Tier gate

    static let tiersKey = "DARKBLOOM_QWEN4_CHIP_TIERS"

    enum Tiers: Equatable, Sendable {
        case maxAndUltra
        case ultraOnly
    }

    /// Unset (or empty) is Max and Ultra; `ultra` narrows to Ultra. Anything
    /// else is rejected: the default applies and `rejected` names the value.
    static func tiers(_ raw: String?) -> (tiers: Tiers, rejected: String?) {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch value {
        case "": return (.maxAndUltra, nil)
        case "ultra": return (.ultraOnly, nil)
        default: return (.maxAndUltra, value)
        }
    }

    static func qualifies(family: ChipFamily?, tier: ChipTier?, memoryGb: UInt64?, tiers: Tiers) -> Bool {
        guard family == .m5, let tier, let memoryGb, memoryGb >= minimumMemoryGb else { return false }
        switch tiers {
        case .maxAndUltra: return tier == .max || tier == .ultra
        case .ultraOnly: return tier == .ultra
        }
    }

    static let processTiers: Tiers = {
        let parsed = tiers(ProcessInfo.processInfo.environment[tiersKey])
        if let rejected = parsed.rejected {
            logger.error("\(tiersKey)=\(rejected) is not accepted (only `ultra` narrows the tiers); M5 Max and M5 Ultra apply")
        }
        return parsed.tiers
    }()

    static let processMemoryGb: UInt64 = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)

    static let qualifiesInProcess: Bool = qualifies(
        family: EngineV2Factory.servingChipIdentity?.family, tier: EngineV2Factory.servingChipIdentity?.tier,
        memoryGb: processMemoryGb, tiers: processTiers)

    /// Tests only (nil: this process's decision).
    @TaskLocal static var qualifiesOverride: Bool?

    static var qualifiesHere: Bool { qualifiesOverride ?? qualifiesInProcess }

    /// Flash-Next by its registry model ID or by its native type
    /// (`qwen4_exp`, `qwen4_exp_text`), in any case and spacing.
    public static func isFlashNext(modelID: String?, modelType: String?) -> Bool {
        if Qwen4ModelIdentity.build(for: modelID) == .flashNext { return true }
        switch modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "qwen4_exp", "qwen4_exp_text": return true
        default: return false
        }
    }

    /// `models` less every Qwen4 build this policy governs when this Mac does
    /// not qualify, and less each Flash-Next row network serving withholds
    /// (`flashNextWithheldReason`). Every outbound model list goes through here.
    static func advertisable(
        _ models: [ModelInfo], qualifies: Bool = qualifiesHere,
        pinsMemoryResidency: Bool = ServiceLaunchCheck.enforcedInThisBuild, memoryGb: Double = Double(processMemoryGb)
    ) -> [ModelInfo] {
        models.filter {
            (qualifies || !governs(modelType: $0.modelType))
                && flashNextWithheldReason($0, pinsMemoryResidency: pinsMemoryResidency, memoryGb: memoryGb) == nil
        }
    }

    // MARK: - Flash-Next with its n-gram table in memory

    static let offersResidentFlashNext = false

    /// Why network serving does not offer `model`, or nil to offer it.
    ///
    /// A release build serves the network with every native Qwen4 n-gram
    /// table in memory and never reads one from SSD
    /// (`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`), so the
    /// scanner quotes Flash-Next with its whole table resident: no
    /// `ssd_offloaded_weight_bytes` and the ordinary padded estimate
    /// (`Qwen4ExpMmapFootprint`, `Qwen4ExpLoadFootprint`). If enabled after
    /// qualification, the quote must fit this Mac's load budget, the memory cap less
    /// the activation floor and minimum KV headroom
    /// (`AutopilotBuildEligibility.fitsLoadBudget`, which the coordinator's
    /// servability check mirrors). A row still quoted with SSD-offloaded bytes
    /// would understate the memory it loads into, so it is not offered either.
    /// Without the pin (`pinsMemoryResidency` false: a debug build, where SSD
    /// offload is allowed) and for every other model, nil.
    static func flashNextWithheldReason(_ model: ModelInfo, pinsMemoryResidency: Bool, memoryGb: Double,
                                        offersResident: Bool = offersResidentFlashNext) -> String? {
        guard pinsMemoryResidency, isFlashNext(modelID: model.id, modelType: model.modelType) else { return nil }
        guard offersResident else { return "\(model.id) is unavailable for network serving in this release" }
        if let offloaded = model.ssdOffloadedWeightBytes, offloaded > 0 {
            return "\(model.id) was quoted with \(offloaded) bytes of its n-gram table on SSD, "
                + "but network serving keeps the table in memory"
        }
        let modelIDs = [model.id]
        guard !AutopilotBuildEligibility.fitsLoadBudget(sizeGb: model.estimatedMemoryGb, memoryGb: memoryGb, modelIDs: modelIDs)
        else { return nil }
        let budget = AutopilotBuildEligibility.loadBudgetGiB(memoryGb: memoryGb, modelIDs: modelIDs)
        return "\(model.id) needs \(String(format: "%.1f", model.estimatedMemoryGb)) GB with its n-gram table in memory "
            + "(network serving never offloads it to SSD), more than this Mac's \(String(format: "%.1f", budget)) GB load budget"
    }

    /// `flashNextWithheldReason` for this process: pinned in a release build,
    /// against this Mac's physical memory.
    public static func flashNextWithheldReason(_ model: ModelInfo) -> String? {
        flashNextWithheldReason(
            model, pinsMemoryResidency: ServiceLaunchCheck.enforcedInThisBuild, memoryGb: Double(processMemoryGb))
    }

    // MARK: - Ceiling

    static let concurrencyKey = "DARKBLOOM_QWEN4_TIER_CONCURRENCY"

    /// The ceiling for this chip tier (nil: the Mac does not qualify).
    static func baseCeiling(tier: ChipTier?) -> Int? {
        switch tier {
        case .max?: return 2
        case .ultra?: return 4
        default: return nil
        }
    }

    struct Ceiling: Equatable, Sendable {
        /// Network requests at once, at most.
        var limit: Int
        /// The edge counter refuses past `limit` (`off` turns only this off).
        var counterOn: Bool
    }

    /// Unset: the base ceiling, counter on. An integer 1…base lowers both the
    /// advertised value and the counter. `off` turns off only the counter; the
    /// advertised value stays the base. Anything else is rejected.
    static func ceiling(_ raw: String?, base: Int) -> (ceiling: Ceiling, rejected: String?) {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if value.isEmpty { return (Ceiling(limit: base, counterOn: true), nil) }
        if value == "off" { return (Ceiling(limit: base, counterOn: false), nil) }
        if let n = Int(value), (1...base).contains(n) { return (Ceiling(limit: n, counterOn: true), nil) }
        return (Ceiling(limit: base, counterOn: true), value)
    }

    static let processCeiling: Ceiling? = {
        guard qualifiesInProcess, let base = baseCeiling(tier: EngineV2Factory.servingChipIdentity?.tier) else { return nil }
        let parsed = ceiling(ProcessInfo.processInfo.environment[concurrencyKey], base: base)
        if let rejected = parsed.rejected {
            logger.error("\(concurrencyKey)=\(rejected) is not accepted (1…\(base) or `off`); \(base) applies")
        }
        return parsed.ceiling
    }()

    /// Tests only (nil: this process's ceiling).
    @TaskLocal static var ceilingOverride: Ceiling?

    static var ceilingHere: Ceiling? { ceilingOverride ?? processCeiling }

    /// The heartbeat's `max_concurrency` for one Qwen4 slot: today's value, at
    /// most this row's own network requests plus the slots the Mac has left
    /// (`limit` minus the OTHER Qwen4 rows' network requests); never above the
    /// ceiling. Every other type is unchanged.
    static func advertisedMaxConcurrency(_ today: Int, modelType: String?, modelId: String,
                                         ceiling: Ceiling? = ceilingHere, edge: EdgeCounter = edgeHere) -> Int {
        guard governs(modelType: modelType), let ceiling else { return today }
        return qwen4MaxConcurrency(today, modelId: modelId, ceiling: ceiling, edge: edge)
    }

    /// A Qwen4 slot's row (its ceiling adopted at slot construction). Never 0
    /// while today's value isn't: to the coordinator a 0 means "not reported"
    /// and falls back to a hardware figure, which would draw MORE requests.
    /// So a row whose shared slots are all taken by the other Qwen4 rows
    /// advertises 1 (the edge counter still refuses past the Mac's total).
    static func qwen4MaxConcurrency(_ today: Int, modelId: String, ceiling: Ceiling, edge: EdgeCounter = edgeHere) -> Int {
        guard today > 0 else { return today }
        let (total, mine) = edge.snapshot(modelId)
        return min(today, max(1, ceiling.limit - (total - mine)))
    }

    // MARK: - The coordinator edge

    /// This process's counter for network requests at the coordinator edge.
    static let edge = EdgeCounter()

    /// Tests only (nil: this process's counter).
    @TaskLocal static var edgeOverride: EdgeCounter?

    static var edgeHere: EdgeCounter { edgeOverride ?? edge }

    /// The Mac's network requests for every Qwen4-type model: ONE total checked
    /// and incremented under a lock (never suspends), plus each model's share
    /// for the heartbeat rows; release is synchronous and idempotent.
    final class EdgeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var inFlight: [String: Int] = [:]
        private var all = 0

        /// Every Qwen4 model's network requests on this Mac.
        var total: Int { lock.withLock { all } }

        /// One model's network requests.
        func count(_ model: String) -> Int { lock.withLock { inFlight[model, default: 0] } }

        /// The Mac's total and one model's share, read together under one lock.
        func snapshot(_ model: String) -> (total: Int, mine: Int) {
            lock.withLock { (all, inFlight[model, default: 0]) }
        }

        /// A ticket when the Mac's total is under `limit`, else nil (refuse).
        func tryAcquire(model: String, limit: Int) -> Ticket? {
            let admitted: Bool = lock.withLock {
                guard all < limit else { return false }
                all += 1
                inFlight[model, default: 0] += 1
                return true
            }
            return admitted ? Ticket(counter: self, model: model) : nil
        }

        fileprivate func release(_ model: String) {
            lock.withLock {
                let current = inFlight[model, default: 0]
                guard current > 0 else { return }
                inFlight[model] = current - 1
                all = max(0, all - 1)
            }
        }
    }

    final class Ticket: @unchecked Sendable {
        private let lock = NSLock()
        private weak var counter: EdgeCounter?
        let model: String
        private var released = false

        fileprivate init(counter: EdgeCounter, model: String) {
            self.counter = counter
            self.model = model
        }

        /// Idempotent: the first call decrements, later calls do nothing.
        func release() {
            let first: Bool = lock.withLock {
                guard !released else { return false }
                released = true
                return true
            }
            if first { counter?.release(model) }
        }

        var isReleased: Bool { lock.withLock { released } }

        deinit {
            if !isReleased {
                Qwen4NetworkPolicy.logger.error("qwen4 network ceiling: a ticket for \(model) was never released; released now")
                release()
            }
        }
    }

    // MARK: - The LaunchAgent

    /// The two switches as an installed service carries them: each only at a
    /// value its own parser accepts (the same parsers as above), so a value
    /// that would be rejected is never written into the plist.
    static func passthrough(from environment: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        if let raw = environment[tiersKey] {
            let parsed = tiers(raw)
            if parsed.rejected == nil, parsed.tiers == .ultraOnly { out[tiersKey] = "ultra" }
        }
        if let raw = environment[concurrencyKey] {
            // The widest base (an M5 Ultra's); a Max rejects 3 or 4 itself at start.
            let parsed = ceiling(raw, base: 4)
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if parsed.rejected == nil, !value.isEmpty { out[concurrencyKey] = value }
        }
        return out
    }
}
