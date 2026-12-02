// Keep useful KV space after fixed request workspace.
import Foundation
import MLXLMCommon

extension EngineV2Bridge {
    /// The fixed charge, not native shutdown tracking, determines whether an
    /// ordinary engine needs this limit. Unknown overhead must fail closed;
    /// zero-overhead ordinary engines retain their existing serving width.
    var usesMemoryLimitedConcurrency: Bool {
        ownedEngine is EngineV2
            && (tracksNativeShutdown || maximumRequestOverheadBytes() != 0)
    }

    /// Engines reserve fixed recurrent/MTP/prefill workspace per request. A grant
    /// shrink must reduce concurrency before reserving every possible future
    /// workspace in the heartbeat. Otherwise a loaded model advertises zero
    /// tokens even when one or more requests still fit.
    func memoryLimitedConcurrency(configured: Int, capacityBytes: Int? = nil) -> Int {
        guard usesMemoryLimitedConcurrency else { return configured }
        return Self.fixedWorkspaceConcurrencyLimit(configured: configured,
            capacityBytes: capacityBytes ?? admissionCapacityBytes(),
            requestOverheadBytes: maximumRequestOverheadBytes())
    }

    /// Scalar portion shared by live reporting/admission and policy tests.
    nonisolated static func fixedWorkspaceConcurrencyLimit(
        configured: Int, capacityBytes: Int, requestOverheadBytes: Int?
    ) -> Int {
        guard configured > 0, let overhead = requestOverheadBytes, overhead >= 0 else { return 0 }
        let minimumKV = Int(UnifiedMemoryCap.minimumLoadKVBytes)
        guard capacityBytes >= minimumKV else { return 0 }
        guard overhead > 0 else { return configured }
        return min(configured, (capacityBytes - minimumKV) / overhead)
    }

    /// The admission ledger's ceiling is smaller than the raw KV grant by its
    /// watermark. Also honor a fixed backend pool that cannot grow with it.
    /// GLM also keeps one step's setup free of request reservations.
    func admissionCapacityBytes() -> Int {
        guard let engine = ownedEngine as? EngineV2 else { return 0 }
        let snapshot = engine.capacity()
        var capacity = min(snapshot.kvBytesCapacity, engine.admissibleKVBytesCapacity)
        if snapshot.kvBytesBackendCapacity > 0 {
            capacity = min(capacity, snapshot.kvBytesBackendCapacity)
        }
        return max(0, capacity - glm5NextStepSetupBytes)
    }

    /// Total slot grant needed for one request's workspace and minimum KV.
    /// The cache carve is outside the engine grant and is added exactly once.
    /// Int.max means no serviceable grant can be proven.
    func minimumServiceableGrantBytes() -> Int {
        let minimumKV = Int(UnifiedMemoryCap.minimumLoadKVBytes)
        guard usesMemoryLimitedConcurrency else { return minimumKV }
        guard maxConcurrentRequests > 0, let overhead = maximumRequestOverheadBytes(),
            let engine = ownedEngine as? EngineV2 else { return Int.max }
        // The ledger's capacity and admissible ceiling come from ONE ledger
        // read, so a step-published gauge can't pair a stale capacity with a
        // live admissible. Occupied request bytes are not subtracted.
        let snapshot = engine.capacity()
        let ceilings = engine.admissionCeilings
        let engineFloor: Int
        if tracksNativeShutdown {
            // The native execution profile retains its validated 5% policy.
            let (fixed, overflow) = overhead.addingReportingOverflow(glm5NextStepSetupBytes)
            engineFloor = overflow ? Int.max : Self.minimumNativeGrantBytes(fixedRequestBytes: fixed)
        } else {
            guard let admissionWatermarkFraction else { return Int.max }
            engineFloor = Self.minimumOrdinaryGrantBytes(
                fixedRequestBytes: overhead,
                capacityBytes: ceilings.bytesCapacity,
                admissibleCapacityBytes: ceilings.admissibleBytesCapacity,
                watermarkFraction: admissionWatermarkFraction)
        }
        guard engineFloor < Int.max else { return Int.max }
        if kvBackendKind == .paged, snapshot.pagedStorage == nil,
            snapshot.kvBytesBackendCapacity > 0,
            engineFloor > snapshot.kvBytesBackendCapacity {
            return Int.max
        }
        // Pinned entries can outlive a cache-budget shrink. Its construction
        // bound covers both the resized budget and those retained entries.
        let carve = engine.hybridPrefixCache?.config.maximumBytes ?? 0
        let (total, overflow) = engineFloor.addingReportingOverflow(carve)
        return carve < 0 || overflow ? Int.max : total
    }

    /// Preserve the actual watermark, not an effective ratio that would scale
    /// a fixed external reserve down when a slot shrinks. A saturated ceiling
    /// cannot reveal that reserve and therefore cannot prove a future floor.
    nonisolated static func minimumOrdinaryGrantBytes(
        fixedRequestBytes: Int, capacityBytes: Int, admissibleCapacityBytes: Int,
        watermarkFraction: Double
    ) -> Int {
        guard fixedRequestBytes >= 0, capacityBytes > 0, admissibleCapacityBytes > 0,
            watermarkFraction.isFinite, watermarkFraction >= 0, watermarkFraction < 1
        else { return Int.max }
        let watermark = Int(Double(capacityBytes) * watermarkFraction)
        let watermarkedCapacity = capacityBytes - watermark
        guard admissibleCapacityBytes <= watermarkedCapacity else { return Int.max }
        let externalReserve = watermarkedCapacity - admissibleCapacityBytes
        let (requestAndKV, requestOverflow) = fixedRequestBytes.addingReportingOverflow(
            Int(UnifiedMemoryCap.minimumLoadKVBytes))
        let (required, reserveOverflow) = requestAndKV.addingReportingOverflow(externalReserve)
        guard !requestOverflow, !reserveOverflow else { return Int.max }
        guard watermarkFraction > 0 else { return required }
        guard Int.max - Int(Double(Int.max) * watermarkFraction) >= required else { return Int.max }

        // Match the SDK's integer truncation at every boundary, without a
        // floating-point inverse rounding below the required byte ceiling.
        var lower = required
        var upper = Int.max
        while lower < upper {
            let candidate = lower + (upper - lower) / 2
            if candidate - Int(Double(candidate) * watermarkFraction) >= required {
                upper = candidate
            } else {
                lower = candidate + 1
            }
        }
        return lower
    }

    /// Native publication remains owned by its transaction. Ordinary slot
    /// assembly must not publish a bridge that already has zero serving width.
    func requireServiceableOrdinaryGrant() throws {
        guard usesMemoryLimitedConcurrency, !tracksNativeShutdown else { return }
        guard effectiveServingConcurrency > 0 else { throw EngineV2ProductionError.noKVHeadroom }
    }

    /// The one sub-floor predicate the heartbeat and the service allowance
    /// share: this EngineV2 slot's last requested grant, before any carve,
    /// is below `UnifiedMemoryCap.minimumLoadKVBytes`. An unset grant never
    /// counts. Every floor is at least the minimum on the grant, so a slot at
    /// or above its own floor is never below it.
    func grantBelowMinimumKV() -> Bool {
        Self.isBelowMinimumKV(grant: lastRequestedKVBytesCapacity, isEngineV2: ownedEngine is EngineV2)
    }

    /// `DARKBLOOM_SUB_FLOOR_REFUSAL`: unset or any other value keeps the
    /// sub-floor rule (`grantBelowMinimumKV`: an EngineV2 slot whose grant is
    /// below `UnifiedMemoryCap.minimumLoadKVBytes` advertises width 0 and
    /// refuses new requests); `0`, `off`, `false` or `no` (trimmed, any
    /// letter case) turns it off, so such a slot keeps its width and serves,
    /// as in 0.10.19. Read once per process.
    static let subFloorRefusalKey = "DARKBLOOM_SUB_FLOOR_REFUSAL"
    static let subFloorRefusalEnabled = isSubFloorRefusalEnabled(
        ProcessInfo.processInfo.environment[subFloorRefusalKey])

    nonisolated static func isSubFloorRefusalEnabled(_ value: String?) -> Bool {
        guard let value else { return true }
        let word = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "off", "false", "no"].contains(word)
    }

    /// The sub-floor rule: an EngineV2 slot with a requested grant below the
    /// minimum KV grant, while the rule is on. An unset grant never counts.
    nonisolated static func isBelowMinimumKV(
        grant: Int?, isEngineV2: Bool, enabled: Bool = subFloorRefusalEnabled
    ) -> Bool {
        guard enabled, isEngineV2, let grant else { return false }
        return grant < Int(UnifiedMemoryCap.minimumLoadKVBytes)
    }

    /// Refusals the sub-floor predicate made at the service allowance.
    var subFloorRefusalCountForTesting: Int { subFloorRefusals }

    /// A rebuild of a live slot keeps the grant last requested of the bridge
    /// it replaces, without resizing anything.
    func carryRequestedKVBytesCapacity(_ bytes: Int) {
        lastRequestedKVBytesCapacity = bytes
    }

    nonisolated static func minimumNativeGrantBytes(fixedRequestBytes: Int) -> Int {
        guard fixedRequestBytes >= 0 else { return Int.max }
        let denominator = 100 - MiMoV26AdmissionGeometry.admissionWatermarkPercent
        let (required, addOverflow) = fixedRequestBytes.addingReportingOverflow(
            Int(UnifiedMemoryCap.minimumLoadKVBytes))
        let (scaled, multiplyOverflow) = required.multipliedReportingOverflow(by: 100)
        let (rounded, roundOverflow) = scaled.addingReportingOverflow(denominator - 1)
        guard !addOverflow, !multiplyOverflow, !roundOverflow else { return Int.max }
        return rounded / denominator
    }
}
