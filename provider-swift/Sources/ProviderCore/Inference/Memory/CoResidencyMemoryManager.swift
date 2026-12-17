import Foundation

// Copyright © 2026 Eigen Labs.
//
// Multi-model co-residency memory policy (pure; Foundation only).
//
// The provider already owns one byte invariant (UnifiedMemoryCap), one process
// byte ledger (ProcessMemoryLedger), a fair-share KV grant re-slice, and an
// LRU load-time eviction path. This planner adds the missing cross-model
// arbitration between them, behind the default-off DARKBLOOM_CORESIDENCY_MM
// switch:
//
//   * reclaim non-model memory first (prefix tier, retained KV segments,
//     MLX buffer cache);
//   * shrink over-provisioned survivor KV grants toward their serviceability
//     floors BEFORE evicting any resident model (weights-vs-KV arbitration);
//   * pick eviction victims by least-recent use, with deterministic tie breaks;
//   * refuse a load whose target was evicted within the anti-thrash window and
//     that would immediately evict another resident (ping-pong swap guard).
//
// With the provider switch off none of this runs. Every decision is pure so
// the policy is testable without MLX or a GPU.

/// The default-off provider switch for the co-residency memory manager.
public enum CoResidencyMemoryPolicy {
    public static let environmentKey = "DARKBLOOM_CORESIDENCY_MM"

    /// The SDK's own mmap/lazy weight-loading switch (read by MLXLMCommon).
    /// Forwarded by the provider LaunchAgent beside the provider switch.
    public static let mmapWeightsEnvironmentKey = "DARKBLOOM_MMAP_WEIGHTS"

    public static let defaultAntiThrashWindowSeconds: Double = 30

    /// True only for an explicit on word; unset, empty, 0, off and unknown
    /// values keep the parent path byte for byte.
    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
    }

    public static func isMmapWeightsEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[mmapWeightsEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !["0", "false", "no", "off"].contains(raw)
    }
}

/// Pure planning policy for a multi-model Mac. No MLX, allocation or locks:
/// the caller gathers one coherent snapshot and applies the returned actions.
public enum CoResidencyMemoryPlanner {
    public static let bytesPerGiB: Double = 1024 * 1024 * 1024

    /// One resident model as the memory decision sees it. Ages are seconds
    /// before the decision instant, so wall/monotonic clock mixing never
    /// leaks into the policy.
    public struct Resident: Equatable, Sendable {
        public let modelId: String
        public let weightsBytes: UInt64
        public let kvGrantBytes: UInt64
        public let kvFloorBytes: UInt64
        /// Seconds since this slot was loaded.
        public let loadedAgoSeconds: Double
        /// Seconds since this slot was last used (LRU signal).
        public let usedAgoSeconds: Double
        /// Whether no eviction exclusion protects this slot right now.
        public let isEvictable: Bool

        public init(
            modelId: String, weightsBytes: UInt64, kvGrantBytes: UInt64,
            kvFloorBytes: UInt64, loadedAgoSeconds: Double,
            usedAgoSeconds: Double, isEvictable: Bool
        ) {
            self.modelId = modelId
            self.weightsBytes = weightsBytes
            self.kvGrantBytes = kvGrantBytes
            self.kvFloorBytes = kvFloorBytes
            self.loadedAgoSeconds = loadedAgoSeconds
            self.usedAgoSeconds = usedAgoSeconds
            self.isEvictable = isEvictable
        }
    }

    /// One coherent memory sample, matching ModelLoadAdmission.freeForLoadGb.
    public struct Snapshot: Equatable, Sendable {
        public let totalBytes: UInt64
        public let systemAvailableBytes: UInt64
        public let activeBytes: UInt64
        public let cacheBytes: UInt64
        /// The load reserve (operator reserve / cap hold-back).
        public let reserveBytes: UInt64
        public let activationReserveBytes: UInt64
        public let minimumKVBytes: UInt64
        /// Outstanding unmaterialized ledger commitments (C - M).
        public let outstandingReservationBytes: UInt64
        /// RAM-only prefix-tier bytes charged through the ledger.
        public let reclaimableHostBytes: UInt64
        /// Retained free KV segments the engines still hold.
        public let reclaimableRetainedKVBytes: UInt64

        public init(
            totalBytes: UInt64, systemAvailableBytes: UInt64,
            activeBytes: UInt64, cacheBytes: UInt64, reserveBytes: UInt64,
            activationReserveBytes: UInt64, minimumKVBytes: UInt64,
            outstandingReservationBytes: UInt64,
            reclaimableHostBytes: UInt64 = 0,
            reclaimableRetainedKVBytes: UInt64 = 0
        ) {
            self.totalBytes = totalBytes
            self.systemAvailableBytes = systemAvailableBytes
            self.activeBytes = activeBytes
            self.cacheBytes = cacheBytes
            self.reserveBytes = reserveBytes
            self.activationReserveBytes = activationReserveBytes
            self.minimumKVBytes = minimumKVBytes
            self.outstandingReservationBytes = outstandingReservationBytes
            self.reclaimableHostBytes = reclaimableHostBytes
            self.reclaimableRetainedKVBytes = reclaimableRetainedKVBytes
        }
    }

    public struct Request: Equatable, Sendable {
        public let modelId: String
        public let weightsBytes: UInt64
        public let allowEviction: Bool
        /// Seconds since the target model left memory, when it recently did.
        public let lastEvictedAgoSeconds: Double?

        public init(
            modelId: String, weightsBytes: UInt64,
            allowEviction: Bool, lastEvictedAgoSeconds: Double? = nil
        ) {
            self.modelId = modelId
            self.weightsBytes = weightsBytes
            self.allowEviction = allowEviction
            self.lastEvictedAgoSeconds = lastEvictedAgoSeconds
        }
    }

    public struct Configuration: Equatable, Sendable {
        /// Refuse a load that would evict a resident within this many seconds
        /// of the target model itself being evicted. Zero disables the guard.
        public var antiThrashWindowSeconds: Double
        /// Shrink over-provisioned survivor KV grants before evicting weights.
        public var preshrinkKVBeforeEviction: Bool

        public init(
            antiThrashWindowSeconds: Double = CoResidencyMemoryPolicy
                .defaultAntiThrashWindowSeconds,
            preshrinkKVBeforeEviction: Bool = true
        ) {
            self.antiThrashWindowSeconds = max(0, antiThrashWindowSeconds)
            self.preshrinkKVBeforeEviction = preshrinkKVBeforeEviction
        }
    }

    public enum Action: Equatable, Sendable {
        /// Drop the RAM-only prefix tier, retained KV segments and MLX cache.
        case releaseReclaimableMemory
        /// Lower one survivor's KV ceiling toward its serviceability floor.
        case shrinkKV(modelId: String, fromBytes: UInt64, toBytes: UInt64)
        /// Unload one idle resident model.
        case evict(modelId: String)
    }

    public struct Refusal: Equatable, Sendable {
        public enum Reason: Equatable, Sendable {
            case insufficientMemory
            case evictionDisabled
            case wouldThrash
        }

        public let reason: Reason
        /// The victim the plan would have evicted (wouldThrash only).
        public let victimModelId: String?
        /// Seconds until the anti-thrash window expires (wouldThrash only).
        public let retryAfterSeconds: Double?

        public init(
            reason: Reason, victimModelId: String? = nil,
            retryAfterSeconds: Double? = nil
        ) {
            self.reason = reason
            self.victimModelId = victimModelId
            self.retryAfterSeconds = retryAfterSeconds
        }
    }

    public enum Decision: Equatable, Sendable {
        case admit(availableBytes: UInt64, requiredBytes: UInt64)
        case execute(
            actions: [Action], availableBytes: UInt64, requiredBytes: UInt64,
            residualShortfallBytes: UInt64)
        case refuse(
            Refusal, availableBytes: UInt64, requiredBytes: UInt64)
    }

    /// Bytes free for a load's weights, mirroring ModelLoadAdmission.freeForLoadGb:
    /// min(MLX-free, OS-available) less the load reserve and outstanding
    /// unmaterialized commitments. With releasingReclaimable the MLX cache is
    /// treated as returned, host-tier bytes move out of the ledger commitment
    /// and retained KV segments return to the OS view.
    public static func availableBytes(
        _ snapshot: Snapshot, releasingReclaimable: Bool = false
    ) -> UInt64 {
        let cache = releasingReclaimable ? 0 : snapshot.cacheBytes
        let releasedRetainedKV = releasingReclaimable
            ? min(snapshot.reclaimableRetainedKVBytes, snapshot.activeBytes) : 0
        let activeBytes = releasingReclaimable
            ? snapshot.activeBytes - releasedRetainedKV : snapshot.activeBytes
        let mlxUsed = saturatingAdd(activeBytes, cache)
        let mlxFree = snapshot.totalBytes > mlxUsed
            ? snapshot.totalBytes - mlxUsed : 0
        // RAM-only host bytes are a ledger commitment: releasing them lowers
        // outstanding commitments once, never OS availability as well.
        let releasedHost = releasingReclaimable
            ? min(snapshot.reclaimableHostBytes, snapshot.outstandingReservationBytes)
            : 0
        let realFree = min(mlxFree, snapshot.systemAvailableBytes)
        let outstanding = snapshot.outstandingReservationBytes - releasedHost
        let committed = saturatingAdd(snapshot.reserveBytes, outstanding)
        return realFree > committed ? realFree - committed : 0
    }

    /// Bytes a load requires beyond free memory: weights plus the same
    /// activation reserve and minimum serveable KV the parent load gate and KV
    /// runtime hold (UnifiedMemoryCap.loadHeadroomBytes).
    public static func requiredBytes(
        weightsBytes: UInt64, activationReserveBytes: UInt64,
        minimumKVBytes: UInt64
    ) -> UInt64 {
        saturatingAdd(weightsBytes, saturatingAdd(activationReserveBytes, minimumKVBytes))
    }

    public static func plan(
        snapshot: Snapshot, residents: [Resident], request: Request,
        configuration: Configuration = Configuration()
    ) -> Decision {
        let required = requiredBytes(
            weightsBytes: request.weightsBytes,
            activationReserveBytes: snapshot.activationReserveBytes,
            minimumKVBytes: snapshot.minimumKVBytes)
        let available = availableBytes(snapshot)
        if available >= required {
            return .admit(availableBytes: available, requiredBytes: required)
        }

        var actions: [Action] = []
        var projected = available

        // 1. Non-model reclaimables yield before any KV grant or resident model.
        let hasReclaimable = snapshot.cacheBytes > 0
            || snapshot.reclaimableHostBytes > 0
            || snapshot.reclaimableRetainedKVBytes > 0
        if hasReclaimable {
            let afterReclaim = availableBytes(snapshot, releasingReclaimable: true)
            // Parent releases reclaimable pools once before any KV shrink,
            // eviction or refusal, even when the OS-available term already
            // binds and the projection does not rise.
            actions.append(.releaseReclaimableMemory)
            projected = max(projected, afterReclaim)
            if projected >= required {
                return .execute(
                    actions: actions, availableBytes: available,
                    requiredBytes: required, residualShortfallBytes: 0)
            }
        }

        // 2. Shrink survivor KV slack toward floors before evicting weights.
        //    Idle/evictable residents give up slack first; an unknown floor
        //    (kvFloorBytes > kvGrantBytes) is never touched.
        if request.allowEviction, configuration.preshrinkKVBeforeEviction, projected < required {
            let shortfall = required - projected
            var remaining = shortfall
            let shrinkOrder = residents.sorted { lhs, rhs in
                if lhs.isEvictable != rhs.isEvictable { return lhs.isEvictable }
                if lhs.usedAgoSeconds != rhs.usedAgoSeconds {
                    return lhs.usedAgoSeconds > rhs.usedAgoSeconds
                }
                if lhs.loadedAgoSeconds != rhs.loadedAgoSeconds {
                    return lhs.loadedAgoSeconds < rhs.loadedAgoSeconds
                }
                return lhs.modelId < rhs.modelId
            }
            var shrunk: UInt64 = 0
            for resident in shrinkOrder where remaining > 0 {
                guard resident.kvGrantBytes > resident.kvFloorBytes else { continue }
                let slack = resident.kvGrantBytes - resident.kvFloorBytes
                let delta = min(slack, remaining)
                let target = resident.kvGrantBytes - delta
                actions.append(
                    .shrinkKV(
                        modelId: resident.modelId,
                        fromBytes: resident.kvGrantBytes, toBytes: target))
                remaining -= delta
                shrunk = saturatingAdd(shrunk, delta)
            }
            if shrunk > 0 {
                projected = saturatingAdd(projected, shrunk)
                if projected >= required {
                    return .execute(
                        actions: actions, availableBytes: available,
                        requiredBytes: required, residualShortfallBytes: 0)
                }
            }
        }

        // 3. Weights-only eviction if the shortfall remains.
        let residual = required > projected ? required - projected : 0
        guard residual > 0 else {
            return .execute(
                actions: actions, availableBytes: available,
                requiredBytes: required, residualShortfallBytes: 0)
        }
        guard request.allowEviction else {
            if actions.isEmpty {
                return .refuse(
                    Refusal(reason: .evictionDisabled),
                    availableBytes: available, requiredBytes: required)
            }
            return .execute(
                actions: actions, availableBytes: available,
                requiredBytes: required, residualShortfallBytes: residual)
        }
        let evictable = residents.filter(\.isEvictable).sorted { lhs, rhs in
            // Least recently used first; an exact tie unloads the most
            // recently loaded first (mirrors the regrow LRU); id breaks ties.
            if lhs.usedAgoSeconds != rhs.usedAgoSeconds {
                return lhs.usedAgoSeconds > rhs.usedAgoSeconds
            }
            if lhs.loadedAgoSeconds != rhs.loadedAgoSeconds {
                return lhs.loadedAgoSeconds < rhs.loadedAgoSeconds
            }
            return lhs.modelId < rhs.modelId
        }
        let reclaimableWeights = evictable.reduce(UInt64(0)) {
            saturatingAdd($0, $1.weightsBytes)
        }
        if evictable.isEmpty || saturatingAdd(projected, reclaimableWeights) < required {
            // Feasibility is checked against what the box could reach by
            // evicting every idle resident; never unload a useful model for
            // one that still will not fit. A pending release still runs once
            // before any refusal so the caller replans on the post-release view.
            if actions.first == .releaseReclaimableMemory {
                return .execute(
                    actions: [.releaseReclaimableMemory],
                    availableBytes: available, requiredBytes: required,
                    residualShortfallBytes: residual)
            }
            return .refuse(
                Refusal(reason: .insufficientMemory),
                availableBytes: available, requiredBytes: required)
        }

        var needed: [Resident] = []
        var freed: UInt64 = 0
        for resident in evictable where freed < residual {
            needed.append(resident)
            freed = saturatingAdd(freed, resident.weightsBytes)
        }
        guard let firstVictim = needed.first else {
            return .execute(
                actions: actions, availableBytes: available,
                requiredBytes: required, residualShortfallBytes: residual)
        }

        // 4. Anti-thrash: a model evicted moments ago that can only return by
        //    evicting another resident would ping-pong the box (full weight
        //    reload + hash + engine build each way). Refuse before any
        //    eviction or shrink side effect; a pending release runs once first.
        let window = configuration.antiThrashWindowSeconds
        if window > 0, let evictedAgo = request.lastEvictedAgoSeconds,
            evictedAgo >= 0, evictedAgo < window
        {
            if actions.first == .releaseReclaimableMemory {
                return .execute(
                    actions: [.releaseReclaimableMemory],
                    availableBytes: available, requiredBytes: required,
                    residualShortfallBytes: residual)
            }
            return .refuse(
                Refusal(
                    reason: .wouldThrash,
                    victimModelId: firstVictim.modelId,
                    retryAfterSeconds: window - evictedAgo),
                availableBytes: available, requiredBytes: required)
        }

        actions.append(contentsOf: needed.map { .evict(modelId: $0.modelId) })
        return .execute(
            actions: actions, availableBytes: available,
            requiredBytes: required, residualShortfallBytes: 0)
    }

    static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}
