import Foundation

/// The adapter `DistributedInstalledSession` uses for every lifecycle event
/// when `DARKBLOOM_CLUSTER_SESSION_FSM` is enabled. Keeping the call sequence
/// here makes the switch-ON path testable without loading a model or opening a
/// link. Fail-closed methods throw when the reducer rejects an event the parent
/// runtime cannot legally skip; observational events ignore rejections so a
/// stop can never be blocked by an out-of-phase ledger.
public final class ClusterSessionFsmIntegration: @unchecked Sendable {
    private let lock = NSLock()
    private let driver: ClusterSessionFsmDriver

    public init(driver: ClusterSessionFsmDriver) {
        self.driver = driver
    }

    public var state: ClusterSessionFsmState { driver.state }
    public var isPersistenceLatched: Bool { driver.isPersistenceLatched }
    public var canAdmit: Bool { driver.canAdmit }

    private func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func requireAccepted(_ transition: ClusterSessionTransition) throws {
        if let rejection = transition.rejection, rejection != .duplicate {
            throw ClusterSessionFsmError.rejection(rejection)
        }
    }

    public func prepare(epoch: String, now: UInt64, prepareDeadline: UInt64) throws {
        try synchronized {
            try requireAccepted(driver.beginNewSession(
                epoch: epoch, now: now, prepareDeadline: prepareDeadline
            ))
        }
    }

    public func peerPreparedAndStart(peerRank: Int, now: UInt64) throws {
        try synchronized {
            let prepared = driver.submit(.rankPrepared(rank: peerRank, now: now))
            if let rejection = prepared.rejection, rejection != .duplicate {
                throw ClusterSessionFsmError.rejection(rejection)
            }
            try requireAccepted(driver.submit(.startRequested(now: now)))
        }
    }

    public func rankLaunched(rank: Int, now: UInt64) throws {
        try synchronized {
            try requireAccepted(driver.submit(.rankLaunched(rank: rank, now: now)))
        }
    }

    public func rankReady(rank: Int, encryptedDataPlane: Bool, peerVerified: Bool, now: UInt64) throws {
        try synchronized {
            try requireAccepted(driver.submit(.rankReady(
                rank: rank, encryptedDataPlane: encryptedDataPlane,
                peerVerified: peerVerified, now: now
            )))
        }
    }

    public func requestAdmitted(now: UInt64) -> Bool {
        synchronized {
            driver.submit(.requestAdmitted(now: now)).rejection == nil
        }
    }

    public func requestFinished(now: UInt64) {
        _ = synchronized { driver.submit(.requestFinished(now: now)) }
    }

    public func requestDrain(now: UInt64) {
        _ = synchronized { driver.submit(.drainRequested(now: now)) }
    }

    public func beginStop(abnormal: Bool, now: UInt64) {
        synchronized {
            if abnormal {
                _ = driver.submit(.failureObserved(now: now, reason: "session readiness invalidated"))
                return
            }
            switch driver.state.phase {
            case .prepared, .starting, .serving:
                _ = driver.submit(.stopRequested(now: now))
            case .idle, .draining, .stopping, .quarantined, .released:
                break
            }
        }
    }

    public func releaseProof(rank: Int, cleanupObserved: Bool, now: UInt64) {
        synchronized {
            if cleanupObserved {
                _ = driver.submit(.cleanupObserved(rank: rank, now: now))
            }
            _ = driver.submit(.releaseAcknowledged(rank: rank, now: now))
        }
    }

    public func stopWaitFinished(now: UInt64) {
        _ = synchronized { driver.submit(.stopWaitFinished(now: now)) }
    }
}
