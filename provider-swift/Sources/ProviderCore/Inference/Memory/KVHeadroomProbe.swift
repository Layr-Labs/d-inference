// Copyright © 2026 Eigen Labs.
//
// Live KV-headroom probe — scheduler-free home (v0.7.5).
//
// Re-homed from the retired `BatchScheduler+Telemetry` implementation's
// `measuredLiveKVHeadroomBytes` / `hasServeableKVHeadroom`: pure
// `UnifiedMemoryCap` math over the MLX + OS memory counters, used by the
// post-load guards (a model that loads with no serveable KV headroom is
// unloaded + 503'd instead of advertising a slot whose every request the KV
// gate would reject). `ensureModelLoaded` reads the counters through the
// owner's `GlobalKVCacheBudget`; the other forms read them live.

import Foundation
import MLX

public enum KVHeadroomProbe {
    /// MEASURED live KV headroom in bytes right now —
    /// `UnifiedMemoryCap.liveKVHeadroomBytes` computed from actual MLX usage
    /// (`active + cache`, reflecting every co-resident model's weights and
    /// KV) clamped to real OS-available memory. NO floor is applied, so it
    /// reports a true zero when the cap is already exhausted.
    /// `activationReserveBytes` is the reserve the caller's serving set
    /// resolves to (`UnifiedMemoryCap.resolvedActivationReserveBytes
    /// (modelIDs:)`); nil keeps the flat default. The load gate and this
    /// measured guard MUST carve the same reserve, or a model the gate
    /// admits at the serving-set floor is unloaded here against the larger
    /// flat one — the admit-then-fail churn #653 removes.
    public static func measuredLiveKVHeadroomBytes(
        activationReserveBytes: UInt64? = nil,
        configReserveBytes: UInt64 = 0
    ) -> UInt64 {
        let mlxUsed = UInt64(max(0, MLX.GPU.activeMemory)) + UInt64(max(0, MLX.GPU.cacheMemory))
        return UnifiedMemoryCap.liveKVHeadroomBytes(
            mlxUsedBytes: mlxUsed,
            systemAvailableBytes: SystemMemory.availableBytes() ?? .max,
            activationReserveBytes: activationReserveBytes,
            configReserveBytes: configReserveBytes)
    }

    /// The same measurement over one sample from `budget`'s memory reader.
    /// A load owner's post-load guards use this, so they read memory from the
    /// source its load admission reads. The production budget samples the
    /// live MLX and OS counters that the parameterless form reads.
    static func measuredLiveKVHeadroomBytes(
        budget: GlobalKVCacheBudget, activationReserveBytes: UInt64, configReserveBytes: UInt64 = 0
    ) -> UInt64 {
        let sample = budget.memoryHeadroomSnapshot()
        let (mlxUsed, overflow) = sample.activeBytes.addingReportingOverflow(sample.cacheBytes)
        return UnifiedMemoryCap.liveKVHeadroomBytes(
            physicalBytes: sample.totalBytes,
            mlxUsedBytes: overflow ? .max : mlxUsed,
            systemAvailableBytes: sample.systemAvailableBytes,
            activationReserveBytes: activationReserveBytes, configReserveBytes: configReserveBytes)
    }

    /// Post-load guard: true iff the freshly-loaded model leaves at least
    /// the minimum serveable KV headroom under the cap. When false the
    /// caller must unload + clearCache + reject — keeping the model would
    /// advertise a "loaded but unserveable" slot (the v0.7.2 black-hole
    /// shape). Trim the cold-load buffer pool (`MLX.Memory.clearCache()`)
    /// BEFORE probing, or transient load buffers false-reject a serveable
    /// model.
    public static func hasServeableKVHeadroom(
        activationReserveBytes: UInt64? = nil,
        configReserveBytes: UInt64 = 0
    ) -> Bool {
        UnifiedMemoryCap.loadIsServeable(
            measuredLiveKVHeadroomBytes: measuredLiveKVHeadroomBytes(
                activationReserveBytes: activationReserveBytes,
                configReserveBytes: configReserveBytes))
    }

    /// Post-BRIDGE serveable-KV verdict for a freshly-built slot.
    ///
    /// The question this guard answers is "does this slot have at least
    /// `UnifiedMemoryCap.minimumLoadKVBytes` of KV to serve with?" — and
    /// the honest measurement differs by backend:
    ///
    ///   * CONTIGUOUS: KV allocates lazily from free headroom, so measure
    ///     live headroom (the classic guard).
    ///   * PAGED: require both a serveable backend ceiling and the same
    ///     minimum residual whole-machine headroom. Segmented storage reports
    ///     its mutable admitted grant; an explicit fixed-reference pool reports
    ///     physical capacity. An empty segmented pool need not commit pages to
    ///     pass this guard. Live headroom still catches engine/JIT residency and
    ///     concurrent OS pressure before the newly built slot is advertised.
    ///
    /// Pure over its inputs (the live measurement is a defaulted
    /// autoclosure) so the matrix is unit-testable without touching MLX
    /// counters.
    public static func postBuildServeable(
        kvBackendKind: EngineV2KVBackendKind,
        pagedPoolBytes: UInt64,
        activationReserveBytes: UInt64? = nil,
        configReserveBytes: UInt64 = 0,
        measuredHeadroomBytes: @autoclosure () -> UInt64? = nil
    ) -> Bool {
        let measured = measuredHeadroomBytes()
            ?? measuredLiveKVHeadroomBytes(
                activationReserveBytes: activationReserveBytes,
                configReserveBytes: configReserveBytes)
        switch kvBackendKind {
        case .paged:
            return pagedPoolBytes >= UnifiedMemoryCap.minimumLoadKVBytes
                && UnifiedMemoryCap.loadIsServeable(measuredLiveKVHeadroomBytes: measured)
        case .contiguous:
            return UnifiedMemoryCap.loadIsServeable(measuredLiveKVHeadroomBytes: measured)
        }
    }
}
