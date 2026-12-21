import Foundation

/// Default-off unified category accounting and budgets over `ProcessMemoryLedger`.
///
/// The process ledger already admits every provider allocation owner against one
/// global cap (`active + cache + unmaterialized commitments <= cap - activation
/// reserve`). That global bound cannot say which class of memory spent it: a RAM
/// prefix cache, SSD/checkpoint scratch or distributed media host buffer can hold
/// headroom a model load or request KV needs, and diagnostic snapshots mix all
/// owners together. When `DARKBLOOM_UNIFIED_MEMORY_BUDGET` is on, every owner
/// carries a category and the ledger enforces an integer class ceiling on growth
/// as well as the existing global bound. Off (including any unrecognized value),
/// the ledger and its snapshots behave exactly as the parent path and
/// `unifiedBudgetSnapshot()` returns nil.
enum UnifiedMemoryBudget {
    /// Memory classes for ledger owners. `.native` is the engine's combined
    /// native charge (weights + KV + activations + preparations), which the
    /// engine admission projects as one aggregate and no caller splits.
    enum Category: String, CaseIterable, Sendable {
        /// Pending model loads (padded weight footprint plus one-request setup KV).
        case weights
        /// Request KV and media-decode reservations (`GlobalKVCacheBudget`).
        case kvCache
        /// Host-only buffers: RAM prefix checkpoints, copy/IO scratch and
        /// distributed media ingress.
        case hostBuffer
        /// Native engine aggregate owners, the parent default.
        case native
    }

    /// Per-class ceilings as basis points of usable memory
    /// (`capBytes - activationReserveBytes`). Ceilings are independent maxima:
    /// they may sum above 10,000, while the ledger's existing global bound keeps
    /// the sum of all classes within usable memory. Integer basis points make
    /// every ceiling deterministic and overflow-checked, with floor division.
    struct Shares: Equatable, Sendable {
        let weightsBasisPoints: UInt32
        let kvCacheBasisPoints: UInt32
        let hostBufferBasisPoints: UInt32
        let nativeBasisPoints: UInt32

        /// Defaults leave 10% of usable memory outside the weights and KV
        /// ceilings, cap host buffers at 20%, and keep native engine owners
        /// elastic under the global bound (the parent default).
        static let standard = Shares(
            weightsBasisPoints: 9_000,
            kvCacheBasisPoints: 9_000,
            hostBufferBasisPoints: 2_000,
            nativeBasisPoints: 10_000)

        init(
            weightsBasisPoints: UInt32, kvCacheBasisPoints: UInt32,
            hostBufferBasisPoints: UInt32, nativeBasisPoints: UInt32
        ) {
            self.weightsBasisPoints = min(weightsBasisPoints, Self.fullScale)
            self.kvCacheBasisPoints = min(kvCacheBasisPoints, Self.fullScale)
            self.hostBufferBasisPoints = min(hostBufferBasisPoints, Self.fullScale)
            self.nativeBasisPoints = min(nativeBasisPoints, Self.fullScale)
        }

        static let fullScale: UInt32 = 10_000

        func basisPoints(for category: Category) -> UInt32 {
            switch category {
            case .weights: weightsBasisPoints
            case .kvCache: kvCacheBasisPoints
            case .hostBuffer: hostBufferBasisPoints
            case .native: nativeBasisPoints
            }
        }
    }

    struct Policy: Equatable, Sendable {
        let epoch: UInt64
        /// `max(0, ledgerCapBytes - activationReserveBytes)`.
        let usableBytes: UInt64
        let shares: Shares

        init(epoch: UInt64, usableBytes: UInt64, shares: Shares = .standard) {
            self.epoch = epoch
            self.usableBytes = usableBytes
            self.shares = shares
        }

        func ceilingBytes(for category: Category) -> UInt64 {
            UnifiedMemoryBudget.scale(usableBytes, basisPoints: shares.basisPoints(for: category))
        }
    }

    struct CategorySnapshot: Equatable, Sendable {
        let category: Category
        let chargedBytes: UInt64
        let materializedBytes: UInt64
        let unmaterializedBytes: UInt64
        let ceilingBytes: UInt64
        /// Headroom below the class ceiling, zero when the class is in debt.
        let remainingCeilingBytes: UInt64
        /// Charged bytes above the ceiling after a policy shrink.
        let debtBytes: UInt64
        let ownerCount: Int
        let closingOwnerCount: Int
        /// Growth refusals charged to this class's ceiling or the global bound.
        let refusalCount: UInt64
    }

    struct Snapshot: Equatable, Sendable {
        let policy: Policy
        let totalChargedBytes: UInt64
        let totalMaterializedBytes: UInt64
        let totalUnmaterializedBytes: UInt64
        let remainingGlobalBytes: UInt64
        let globalDebtBytes: UInt64
        /// Fixed `Category.allCases` order for deterministic reports.
        let categories: [CategorySnapshot]
    }

    /// Usable memory for commitments under the ledger policy. Saturates at zero.
    static func usableBytes(capBytes: UInt64, reserveBytes: UInt64) -> UInt64 {
        capBytes > reserveBytes ? capBytes - reserveBytes : 0
    }

    /// `floor(bytes * basisPoints / 10_000)` without overflow or floating point.
    /// Saturates at `UInt64.max`; a zero basis-point share is zero.
    static func scale(_ bytes: UInt64, basisPoints: UInt32) -> UInt64 {
        guard bytes > 0, basisPoints > 0 else { return 0 }
        let whole = bytes / UInt64(Shares.fullScale)
        let remainder = bytes % UInt64(Shares.fullScale)
        let (scaledWhole, overflow) = whole.multipliedReportingOverflow(by: UInt64(basisPoints))
        if overflow { return UInt64.max }
        let scaledRemainder = (remainder * UInt64(basisPoints)) / UInt64(Shares.fullScale)
        let (total, sumOverflow) = scaledWhole.addingReportingOverflow(scaledRemainder)
        return sumOverflow ? UInt64.max : total
    }

    static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    static func subtract(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        lhs > rhs ? lhs - rhs : 0
    }
}

/// Strict opt-in parser for `DARKBLOOM_UNIFIED_MEMORY_BUDGET`. Only an explicit
/// affirmative value enables the budget; unset, empty, restoring and unknown
/// values all leave the parent path running unchanged.
enum UnifiedMemoryBudgetSwitch {
    static let environmentKey = "DARKBLOOM_UNIFIED_MEMORY_BUDGET"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return raw == "1" || raw == "true" || raw == "on" || raw == "yes"
    }
}
