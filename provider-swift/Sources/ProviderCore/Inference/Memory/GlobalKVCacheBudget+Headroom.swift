import Foundation

extension GlobalKVCacheBudget {
    /// One coherent allocator/ownership sample for load and heartbeat readers.
    /// C and C-M have different names so materialized backing is not taxed twice.
    struct HeadroomSnapshot: Sendable {
        let totalBytes: UInt64
        let activeBytes: UInt64
        let cacheBytes: UInt64
        let systemAvailableBytes: UInt64
        let totalOwnedBytes: UInt64
        let unmaterializedCommittedBytes: UInt64
        let activationReserveBytes: UInt64
        let runtimeRemainingBytes: UInt64
        let ownerCount: Int
        let closingOwnerCount: Int
        let materializedBytes: UInt64
        let commitmentDebtBytes: UInt64
        let capBytes: UInt64
        let policyEpoch: UInt64
        let capturedUptimeNanoseconds: UInt64
        /// The part of `unmaterializedCommittedBytes` that checkpoints waiting
        /// in memory hold (`SSDHeldFiles`): a model load takes it back first.
        let waitingFileBytes: UInt64
        /// Commitments a model load has to leave alone.
        var loadCommittedBytes: UInt64 { unmaterializedCommittedBytes - waitingFileBytes }

        /// What a new LOAD claim keeping `systemReserveBytes` of OS-available
        /// memory beside it could charge in this sample: the process ledger's
        /// admission headroom, min(cap - used, available - systemReserveBytes)
        /// - activation reserve, less the commitments not yet materialized
        /// (`ProcessMemoryLedger.replaceCharge`). With no system reserve it is
        /// `runtimeRemainingBytes`.
        func loadClaimRemainingBytes(systemReserveBytes: UInt64) -> UInt64 {
            let (used, overflow) = activeBytes.addingReportingOverflow(cacheBytes)
            guard !overflow else { return 0 }
            let cap = capBytes > used ? capBytes - used : 0
            let system = systemAvailableBytes > systemReserveBytes ? systemAvailableBytes - systemReserveBytes : 0
            let headroom = min(cap, system)
            let admissible = headroom > activationReserveBytes ? headroom - activationReserveBytes : 0
            return admissible > unmaterializedCommittedBytes ? admissible - unmaterializedCommittedBytes : 0
        }
    }

    nonisolated func memoryHeadroomSnapshot() -> HeadroomSnapshot {
        let capturedAt = DispatchTime.now().uptimeNanoseconds
        let sample = processLedger.snapshot()
        return HeadroomSnapshot(
            totalBytes: physicalMemoryBytes,
            activeBytes: sample.usage.activeBytes, cacheBytes: sample.usage.cacheBytes,
            systemAvailableBytes: sample.usage.systemAvailableBytes,
            totalOwnedBytes: sample.chargedBytes,
            unmaterializedCommittedBytes: sample.unmaterializedBytes,
            activationReserveBytes: sample.policy.reserveBytes,
            runtimeRemainingBytes: sample.remainingBytes,
            ownerCount: sample.ownerCount,
            closingOwnerCount: sample.closingOwnerCount,
            materializedBytes: sample.materializedBytes,
            commitmentDebtBytes: sample.commitmentDebtBytes,
            capBytes: sample.policy.capBytes,
            policyEpoch: sample.policy.epoch,
            capturedUptimeNanoseconds: capturedAt,
            waitingFileBytes: min(UInt64(memoryOnlyPool.heldFiles?.bytesInUse ?? 0), sample.unmaterializedBytes))
    }

    /// Existing load-feasibility view, before activation/minimum-KV headroom.
    /// Feasibility is advisory; claimPendingLoad is the actual atomic permit.
    /// Best-case weight GB loadable now: free-for-load with every MLX byte this
    /// process holds credited as reclaimable (an idle resident model unloads for
    /// a cold load), net of `headroomGb`. The heartbeat's `free_for_load_gb`
    /// with no work in flight (`ModelLoadAdmission.maxLoadableWeightGb`).
    nonisolated func bestCaseFreeForLoadGb(headroomGb: Double) -> Double {
        let sample = memoryHeadroomSnapshot()
        let (used, overflow) = sample.activeBytes.addingReportingOverflow(sample.cacheBytes)
        return ModelLoadAdmission.maxLoadableWeightGb(
            totalBytes: sample.totalBytes, systemAvailableBytes: sample.systemAvailableBytes,
            mlxUsedBytes: overflow ? .max : used, reserveBytes: loadReserveBytes, headroomGb: headroomGb,
            outstandingReservationBytes: sample.loadCommittedBytes)
    }

    /// `checkingNow`: a load that looks again because this process has just
    /// freed memory also asks what macOS has available at this moment and takes
    /// the lower answer, so it never starts on an old one.
    nonisolated func availableForLoadGb(checkingNow: Bool = false) -> Double {
        let sample = memoryHeadroomSnapshot()
        // The sample's figure counts the waiting files as available, for they are charged as well.
        let (now, overflow) = ((checkingNow ? currentSystemAvailable() : nil) ?? .max)
            .addingReportingOverflow(sample.waitingFileBytes)
        let current = overflow ? .max : now
        return ModelLoadAdmission.freeForLoadGb(
            totalBytes: sample.totalBytes,
            systemAvailableBytes: min(sample.systemAvailableBytes, current),
            gpuActiveBytes: sample.activeBytes, gpuCacheBytes: sample.cacheBytes,
            reserveBytes: loadReserveBytes,
            outstandingReservationBytes: sample.unmaterializedCommittedBytes)
    }
}
