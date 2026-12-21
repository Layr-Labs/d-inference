// Copyright © 2026 Eigen Labs.
//
// Process-wide registry of active `EngineV2Bridge` instances (one per
// v2-served model). This is the single seam the existing `ProviderLoop`
// plumbing hooks into:
//
//   * `ProviderLoop+Capacity.updateAggregateCapacity` folds
//     `capacitySummary()` slots into the existing heartbeat wire shape.
//   * `ProviderLoop+Cancellation.handleCancellation` fans the coordinator
//     request-id out through `cancel(requestId:)` → `CBv2Engine.cancel`.
//
// Both hooks guard on `ProviderLoop.hasEngineV2Slots` before hopping here,
// so a provider with no loaded model avoids the actor hop.

import Foundation

public actor EngineV2Runtime {
    public static let shared = EngineV2Runtime()

    /// modelId → bridge. There is one bridge per resident model.
    private var bridges: [String: EngineV2Bridge] = [:]
    private let measurementActivity = EngineMeasurementActivity()
    nonisolated let performanceUpdates = EnginePerformanceUpdates()

    /// Test instrumentation: total `capacitySummary()` + `cancel(requestId:)`
    /// invocations. Lets tests prove the zero-slot production paths never
    /// consult the runtime.
    private(set) var consultCount = 0

    /// Public init so tests can build isolated instances; production code
    /// uses `.shared`.
    public init() {}

    // MARK: - Registration (model lifecycle)

    public func register(modelId: String, bridge: EngineV2Bridge) async {
        await bridge.setMeasurementActivity(measurementActivity, updates: performanceUpdates)
        bridges[modelId] = bridge
    }

    /// Remove and return the bridge for `modelId` (caller drives
    /// `bridge.shutdown()` — unregistering must not silently drop
    /// in-flight requests).
    @discardableResult
    public func unregister(modelId: String) -> EngineV2Bridge? {
        bridges.removeValue(forKey: modelId)
    }

    public func bridge(forModel modelId: String) -> EngineV2Bridge? {
        bridges[modelId]
    }

    // MARK: - Heartbeat capacity

    public struct CapacitySummary: Sendable {
        public let slots: [BackendSlotCapacity]
        public let activeRequests: Int

        public static let empty = CapacitySummary(slots: [], activeRequests: 0)
    }

    /// Fleet-level inputs for the heartbeat budget safety clamp. Runtime
    /// re-slicing updates each engine grant as models load and unload; the
    /// heartbeat caller snapshots current residency here so reporting can
    /// fail closed if live memory drifts between re-slices.
    public struct FleetKVContext: Sendable {
        /// Sum of resident model weights across all slots, including each
        /// bridge's own model.
        public let totalResidentWeightBytes: UInt64
        /// Operator `memory_reserve_gb`, in bytes (see `EngineV2KVSizing`).
        public let configReserveBytes: UInt64
        /// The serving set's resolved activation reserve
        /// (`UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs:)`);
        /// nil keeps the flat default. Must match what the grants were sized
        /// with, or the heartbeat clamp disagrees with the grant it clamps.
        public let activationReserveBytes: UInt64?
        /// Injectable for tests; the machine's real memory in production.
        public let physicalBytes: UInt64

        public init(
            totalResidentWeightBytes: UInt64,
            activationReserveBytes: UInt64? = nil,
            configReserveBytes: UInt64 = 0,
            physicalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
        ) {
            self.totalResidentWeightBytes = totalResidentWeightBytes
            self.activationReserveBytes = activationReserveBytes
            self.configReserveBytes = configReserveBytes
            self.physicalBytes = physicalBytes
        }
    }

    /// Per-model heartbeat slots + aggregate active count for every
    /// registered bridge. Sorted by model id so heartbeat payloads are
    /// deterministic. Empty when no models are loaded.
    ///
    /// When `fleetKV` is supplied, each bridge's reported
    /// `activeTokenBudgetMax` is clamped to the sizing function's CURRENT
    /// answer for that engine: its current re-sliced grant capped by the live
    /// fleet budget after the other slots' claims. nil preserves the current
    /// engine figures without the additional safety clamp.
    public func capacitySummary(fleetKV: FleetKVContext? = nil) async -> CapacitySummary {
        consultCount += 1
        guard !bridges.isEmpty else { return .empty }
        // Snapshot every bridge's current admission grant and physical total
        // claim first: bridge i's clamp subtracts the other bridges' claims.
        var grants: [String: Int] = [:]
        var totalClaims: [String: Int] = [:]
        if fleetKV != nil {
            for (modelId, bridge) in bridges {
                grants[modelId] = await bridge.engineKVBytesCapacity()
                totalClaims[modelId] = await bridge.slotKVBytesClaim()
            }
        }
        var slots: [BackendSlotCapacity] = []
        var activeRequests = 0
        for modelId in bridges.keys.sorted() {
            guard let bridge = bridges[modelId] else { continue }
            var clamp: Int?
            if let fleetKV, let grant = grants[modelId] {
                let otherClaims = totalClaims
                    .filter { $0.key != modelId }
                    .map(\.value)
                clamp = EngineV2KVSizing.liveEngineKVBytesBudget(
                    grantedKVBytesCapacity: grant,
                    totalResidentWeightBytes: fleetKV.totalResidentWeightBytes,
                    otherEngineKVCapacities: otherClaims,
                    activationReserveBytes: fleetKV.activationReserveBytes,
                    configReserveBytes: fleetKV.configReserveBytes,
                    physicalBytes: fleetKV.physicalBytes)
            }
            slots.append(await bridge.backendSlotCapacity(kvBytesBudgetClamp: clamp))
            activeRequests += await bridge.activeRequestCount()
        }
        return CapacitySummary(slots: slots, activeRequests: activeRequests)
    }

    /// Every bridge's running requests (`darkbloom status`), by model.
    func runningRequestSamples() async -> [RunningRequestProgressTracker.Sample] {
        var samples: [RunningRequestProgressTracker.Sample] = []
        for modelId in bridges.keys.sorted() {
            guard let bridge = bridges[modelId] else { continue }
            samples += await bridge.runningRequestSamples(model: modelId, unifiedServing: true)
        }
        return samples
    }

    // MARK: - Cancellation fan-out

    /// Forward a coordinator request-id cancellation to whichever bridge
    /// owns it. Returns true when a bridge accepted the cancel; false when
    /// no loaded bridge knows the id.
    ///
    /// O(n) BY DESIGN (hardening review): n is the number of v2-SERVED
    /// MODELS — bounded by the provider's `max_model_slots` (single digits;
    /// production default ≤ 3) — not the number of requests, and each probe
    /// is a dictionary hit inside the owning bridge. Cancellation is a rare,
    /// non-hot event (client disconnects). A request-id → bridge index would
    /// make this O(1) but adds per-request cross-actor register/unregister
    /// traffic on the hot submit/finish paths of every bridge — strictly
    /// more work overall than scanning ≤ 3 entries here.
    @discardableResult
    public func cancel(
        requestId: String, profile: RequestProfileBuilder? = nil
    ) async -> Bool {
        consultCount += 1
        for bridge in bridges.values {
            if await bridge.cancelIfOwned(requestId: requestId, profile: profile) {
                return true
            }
        }
        return false
    }
}
