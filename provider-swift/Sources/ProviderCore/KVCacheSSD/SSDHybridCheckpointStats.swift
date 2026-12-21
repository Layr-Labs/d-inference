import Foundation

public struct SSDHybridCheckpointStats: Sendable {
    public var stageConsumptions = 0
    public var misses = 0
    public var consumedPrefixTokens = 0
    public var stages = 0
    public var stagedBytesInUse = 0
    public var peakStagingReservationBytes = 0
    /// Shared-process mode owns provider Data/crypto buffers separately from
    /// native packing scratch. Includes queued envelopes until actual close.
    public var writeHostBytesInUse = 0
    public var peakWriteHostBytes = 0
    public var writeHostCapacityRefusals = 0
    public var maximumSegmentBytes = 0
    public var filesRead = 0
    public var bytesRead = 0
    public var stageReadBytes = 0
    public var donationReadBytes = 0
    public var filesWritten = 0
    public var bytesWritten = 0
    public var deltaFilesWritten = 0
    public var writesDropped = 0
    public var corruptDropped = 0
    /// Successful removals by the active-store disk-budget enforcer.
    /// Whole-root sweep removals are reported separately, process-wide.
    public var evictions = 0
    /// Recurrent donors whose capture stopped because one of their prompt
    /// ranges ran in a packed prefill cohort (`CBv2RecurrentCheckpointGeometry
    /// .DisarmReason.packed`), once per request. Counts requests, including
    /// prompts below the store's effective-token floor that could never have
    /// written a file; geometry (non-contiguous, overrun), preemption and
    /// media disarms are not counted.
    public var recurrentCaptureDisarmedPacked = 0
    /// Speculative first-sight checkpoints (`cache_first_sight_tokens`).
    /// Local counts only; the coordinator sees ordinary donation outcomes.
    public var speculativeFilesWritten = 0
    public var speculativeBytesWritten = 0
    /// Admitted by the coordinator but refused here: the speculative lane was
    /// full, the speculative allowance was spent or paused, or the disk
    /// budget had no room without evicting another entry.
    public var speculativeRefusedBusy = 0
    public var speculativeRefusedBudget = 0
    public var speculativeRefusedDisk = 0
    /// Withdrawn after a concurrent write left the disk budget exceeded.
    public var speculativeWithdrawn = 0
    /// Speculative jobs a proven donation of the same checkpoint promoted.
    public var speculativePromoted = 0
    public var entries = 0
    public var bytesOnDisk = 0
    /// Cumulative wall time in write jobs, including authentication/maintenance.
    public var writeMilliseconds = 0.0
    /// Cumulative pre-submit stage wall time, including refused attempts.
    public var stageMilliseconds = 0.0
    /// Qualified successful snapshot adoptions credited by the optional policy.
    /// Local diagnostics only; these fields are not added to heartbeat schemas.
    public var retentionAdoptions = 0
    public var retentionSavedMillis = 0.0
}

final class SSDHybridCheckpointStatsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = SSDHybridCheckpointStats()
    private var nextObserverToken: UInt64 = 0
    private var onWriteOrEvict: (token: UInt64, callback: @Sendable () -> Void)?

    @discardableResult
    func setOnWriteOrEvict(_ callback: (@Sendable () -> Void)?) -> UInt64 {
        lock.withLock {
            nextObserverToken &+= 1
            let token = nextObserverToken
            onWriteOrEvict = callback.map { (token, $0) }
            return token
        }
    }

    func clearOnWriteOrEvict(token: UInt64) {
        lock.withLock {
            if onWriteOrEvict?.token == token {
                onWriteOrEvict = nil
            }
        }
    }

    func update(_ body: (inout SSDHybridCheckpointStats) -> Void) {
        let notify: (@Sendable () -> Void)? = lock.withLock {
            let previousWritten = value.filesWritten
            let previousDropped = value.writesDropped
            let previousEvictions = value.evictions
            let previousCorrupt = value.corruptDropped
            body(&value)
            let changed =
                value.filesWritten != previousWritten
                || value.writesDropped != previousDropped
                || value.evictions != previousEvictions
                || value.corruptDropped != previousCorrupt
            return changed ? onWriteOrEvict?.callback : nil
        }
        notify?()
    }

    func snapshot() -> SSDHybridCheckpointStats { lock.withLock { value } }
}

/// Finite work ownership for teardown, including actor-based budget refunds.
final class SSDCheckpointActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func begin() { lock.withLock { pending += 1 } }
    func end() {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            precondition(pending > 0)
            pending -= 1
            guard pending == 0 else { return [] }
            defer { waiters.removeAll() }
            return waiters
        }
        ready.forEach { $0.resume() }
    }
    func waitUntilDrained() async {
        await withCheckedContinuation { continuation in
            let immediate = lock.withLock {
                if pending == 0 { return true }
                waiters.append(continuation)
                return false
            }
            if immediate { continuation.resume() }
        }
    }
}
