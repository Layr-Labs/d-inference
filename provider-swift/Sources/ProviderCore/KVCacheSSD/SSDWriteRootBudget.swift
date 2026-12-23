// Copyright © 2026 Eigen Labs.

import Foundation

/// One root-wide continuous-refill token bucket shared by every SSD prefix
/// cache store writing to the same cache root (up to three model slots per
/// provider), on with `SSDPrefixCachePolicy.writeOrder` or
/// `DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET`; otherwise each store keeps
/// its own `SSDWriteRateLimiter`.
///
/// The shared account keeps one total bucket and one novel-write reserve. The
/// reserve uses the largest requested fraction, so a complete-checkpoint store's
/// novel reserve cannot be starved by another slot that asks for no reserve.
final class SSDWriteRootBudget: @unchecked Sendable {
    private let capBytesPerDay: Double
    private let dailyByteLimit: Int
    private let writeBudget: SSDWriteBudget?
    private let nowSeconds: @Sendable () -> Double
    private let lock = NSLock()
    private let burstFraction: Double
    private let burstBytes: Double
    private let ordered: Bool
    private var novelCapBytesPerDay: Double
    private var tokens: Double
    private var novelTokens: Double
    private var lastRefill: Double

    init(
        capBytesPerDay: Int,
        repeatReserveFraction: Double,
        burstFraction: Double = 1,
        ordered: Bool = false,
        writeBudget: SSDWriteBudget?,
        nowSeconds: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
    ) {
        let cap = Double(max(0, capBytesPerDay))
        let reserve = Self.clampedReserve(repeatReserveFraction)
        self.capBytesPerDay = cap
        self.dailyByteLimit = max(0, capBytesPerDay)
        self.writeBudget = writeBudget
        self.novelCapBytesPerDay = cap * (1 - reserve)
        self.burstFraction = burstFraction
        self.ordered = ordered
        self.burstBytes = SSDWriteRateLimiter.burst(cap: cap, fraction: burstFraction)
        self.tokens = burstBytes
        self.novelTokens = SSDWriteRateLimiter.burst(cap: cap * (1 - reserve), fraction: burstFraction)
        self.nowSeconds = nowSeconds
        self.lastRefill = nowSeconds()
    }

    private static func clampedReserve(_ fraction: Double) -> Double {
        fraction.isFinite ? min(1, max(0, fraction)) : 0
    }

    func raiseNovelReserve(_ fraction: Double) {
        let reserve = Self.clampedReserve(fraction)
        lock.withLock {
            let candidate = capBytesPerDay * (1 - reserve)
            guard candidate < novelCapBytesPerDay else { return }
            novelCapBytesPerDay = candidate
            novelTokens = min(novelTokens, SSDWriteRateLimiter.burst(cap: candidate, fraction: burstFraction))
        }
    }

    func consume(bytes: Int, repeated: Bool, priority: SSDWritePriority? = nil) -> SSDWriteRateLimiter.Decision {
        guard bytes >= 0 else {
            SSDWriteAdmissionMetrics.shared.record(.ledgerUnavailable)
            return .rateLimited
        }
        guard capBytesPerDay > 0 else {
            SSDWriteAdmissionMetrics.shared.record(.admitted)
            return .accepted
        }
        return lock.withLock {
            let now = nowSeconds()
            let available = refilled(now: now)
            tokens = available.total
            novelTokens = available.novel
            lastRefill = max(lastRefill, now)
            let result = decision(bytes: bytes, repeated: repeated, priority: priority, available: available)
            guard result == .accepted else {
                SSDWriteAdmissionMetrics.shared.record(
                    result == .priorityLimited ? .priorityLimited : .tokenBucketExhausted)
                return result
            }
            if let writeBudget,
                writeBudget.admitDetailed(
                    bytes: bytes, capBytesPerDay: dailyByteLimit, now: now, consume: true) != .admitted
            {
                return .rateLimited
            }
            tokens -= Double(bytes)
            if !repeated { novelTokens -= Double(bytes) }
            SSDWriteAdmissionMetrics.shared.record(.admitted)
            return .accepted
        }
    }

    func admission(bytes: Int, repeated: Bool, priority: SSDWritePriority? = nil) -> SSDWriteRateLimiter.Decision {
        guard bytes >= 0 else { return .rateLimited }
        guard capBytesPerDay > 0 else { return .accepted }
        return lock.withLock {
            let now = nowSeconds()
            let result = decision(bytes: bytes, repeated: repeated, priority: priority, available: refilled(now: now))
            guard result == .accepted else {
                SSDWriteAdmissionMetrics.shared.record(
                    result == .priorityLimited ? .priorityLimited : .tokenBucketExhausted)
                return result
            }
            if let writeBudget,
                writeBudget.admitDetailed(
                    bytes: bytes, capBytesPerDay: dailyByteLimit, now: now, consume: false) != .admitted
            {
                return .rateLimited
            }
            return .accepted
        }
    }

    private func decision(
        bytes: Int, repeated: Bool, priority: SSDWritePriority?, available: (total: Double, novel: Double)
    ) -> SSDWriteRateLimiter.Decision {
        guard available.total >= Double(bytes) else { return .rateLimited }
        if ordered {
            return SSDWriteRateLimiter.ordered(
                bytes: bytes, repeated: repeated, priority: priority, total: available.total, burst: burstBytes)
        }
        guard repeated || available.novel >= Double(bytes) else { return .priorityLimited }
        return .accepted
    }

    private func refilled(now: Double) -> (total: Double, novel: Double) {
        let elapsed = max(0, now - lastRefill)
        return (
            min(burstBytes, tokens + elapsed * capBytesPerDay / 86_400),
            min(SSDWriteRateLimiter.burst(cap: novelCapBytesPerDay, fraction: burstFraction),
                novelTokens + elapsed * novelCapBytesPerDay / 86_400)
        )
    }
}

/// Process-wide registry of root-shared write-budget accounts. Keyed by the
/// standardized root, the ledger root presence/value, daily cap and clock ID;
/// a fresh process starts every account full, as the parent per-store limiter
/// does.
final class SSDWriteSharedBudgetRegistry: @unchecked Sendable {
    static let shared = SSDWriteSharedBudgetRegistry()

    private struct Key: Hashable {
        let root: String
        let ledgerRoot: String?
        let capBytesPerDay: Int
        let clockID: String
    }

    private let lock = NSLock()
    private var accounts: [Key: SSDWriteRootBudget] = [:]

    /// `clockID` distinguishes clocks in tests; production slots share the
    /// default system clock and must pass consistent `writeBudget` arguments
    /// for the same root/cap to share one account. A different ledger presence
    /// or ledger root yields a distinct account.
    func account(
        root: URL,
        capBytesPerDay: Int,
        repeatReserveFraction: Double,
        burstFraction: Double = 1,
        ordered: Bool = false,
        writeBudget: SSDWriteBudget?,
        nowSeconds: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        clockID: String = "system"
    ) -> SSDWriteRootBudget {
        let key = Key(
            root: root.standardizedFileURL.path,
            ledgerRoot: writeBudget?.rootURL.standardizedFileURL.path,
            capBytesPerDay: max(0, capBytesPerDay),
            clockID: clockID)
        let account: SSDWriteRootBudget = lock.withLock {
            if let existing = accounts[key] {
                existing.raiseNovelReserve(repeatReserveFraction)
                return existing
            }
            let created = SSDWriteRootBudget(
                capBytesPerDay: capBytesPerDay,
                repeatReserveFraction: repeatReserveFraction,
                burstFraction: burstFraction,
                ordered: ordered,
                writeBudget: writeBudget,
                nowSeconds: nowSeconds)
            accounts[key] = created
            return created
        }
        return account
    }

    func resetForTesting() {
        lock.withLock { accounts.removeAll() }
    }
}
