import Foundation

/// Synchronous process admission. One engine owner supplies its complete native
/// charge C, including private preparations and stages BEFORE allocation.
/// Host-only buffers and pending model loads use separate owners.
///
/// Native Admission owns the geometry, allocation permits and lifecycle. While
/// holding its lock, it projects its complete C, obtains this ledger's acceptance,
/// then commits already validated native metadata. Allocation/eval runs off-lock.
/// Rollback recomputes current native C after aliases drain; it never restores an
/// obsolete process reservation. This ledger has no second preparation formula.
///
/// Materialized M is exact, exclusively owned backing already included in the
/// allocator snapshot. Admission subtracts sum(C - M) from current headroom.
/// Native ownership must prove M; process-wide before/after deltas cannot do so.
///
/// Lock order is native Admission -> this ledger -> allocator counters. The
/// reader must capture coherent active/cache counters, initialize its allocator
/// outside this lock, and never perform I/O, GPU work, actor waits or callbacks.
final class ProcessMemoryLedger: @unchecked Sendable {
    struct Owner: Hashable, Sendable {
        fileprivate let id = UUID()
    }

    struct Revision: Equatable, Sendable {
        fileprivate let id = UUID()
    }

    struct Policy: Equatable, Sendable {
        let epoch: UInt64
        /// Already resolved by the existing unified cap/operator policy.
        let capBytes: UInt64
        let reserveBytes: UInt64
    }

    struct Usage: Equatable, Sendable {
        let activeBytes: UInt64
        let cacheBytes: UInt64
        let systemAvailableBytes: UInt64
    }

    struct OwnerState: Equatable, Sendable {
        let owner: Owner
        let revision: Revision
        let chargedBytes: UInt64
        let materializedBytes: UInt64
        let closing: Bool
    }

    struct Snapshot: Equatable, Sendable {
        let policy: Policy
        let usage: Usage
        let ownerCount: Int
        let closingOwnerCount: Int
        let chargedBytes: UInt64
        let materializedBytes: UInt64
        let unmaterializedBytes: UInt64
        let remainingBytes: UInt64
        /// Outstanding commitments in excess of current policy headroom.
        /// Physical usage can independently exceed the cap with no commitments.
        let commitmentDebtBytes: UInt64
    }

    enum Refusal: Error, Equatable {
        case unknownOwner
        case ownerClosing
        case staleRevision
        case stalePolicy
        case invalidCoverage
        case arithmeticOverflow
        case insufficientCapacity
    }

    enum Retirement: Equatable {
        case retired
        case alreadyRetired
        /// Closing is accepted. Native children still own these bytes; their
        /// final explicit charge reduction removes the owner automatically.
        case draining(chargedBytes: UInt64, materializedBytes: UInt64)
    }

    private struct Record {
        var revision = Revision()
        var charged: UInt64 = 0
        var materialized: UInt64 = 0
        var closing = false
        /// Set only when the default-off unified budget was enabled at init.
        var category: UnifiedMemoryBudget.Category? = nil

        func state(_ owner: Owner) -> OwnerState {
            OwnerState(
                owner: owner, revision: revision, chargedBytes: charged,
                materializedBytes: materialized, closing: closing)
        }
    }

    private let lock = NSLock()
    private let prepareUsage: @Sendable () -> Void
    private let readUsage: @Sendable () -> Usage
    private var policy: Policy
    private var owners: [Owner: Record] = [:]
    private var charged: UInt64 = 0
    private var materialized: UInt64 = 0
    /// Non-nil only when `DARKBLOOM_UNIFIED_MEMORY_BUDGET` was enabled at init.
    private var unifiedPolicy: UnifiedMemoryBudget.Policy?
    private var unifiedClassCharged: [UnifiedMemoryBudget.Category: UInt64] = [:]
    private var unifiedClassMaterialized: [UnifiedMemoryBudget.Category: UInt64] = [:]
    private var unifiedClassRefusals: [UnifiedMemoryBudget.Category: UInt64] = [:]
    /// Per-instance observation only. No callback runs while the ledger lock is
    /// held; nil in production. It observes retire's real empty-owner removal.
    private var emptyOwnerRetirementObserverForTesting: (@Sendable (Owner) -> Void)? = nil

    func setEmptyOwnerRetirementObserverForTesting(
        _ observer: (@Sendable (Owner) -> Void)?
    ) {
        lock.withLock { emptyOwnerRetirementObserverForTesting = observer }
    }

    init(
        policy: Policy, prepareUsage: @escaping @Sendable () -> Void = {},
        readUsage: @escaping @Sendable () -> Usage,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.policy = policy
        self.prepareUsage = prepareUsage
        self.readUsage = readUsage
        if UnifiedMemoryBudgetSwitch.isEnabled(environment: environment) {
            self.unifiedPolicy = .init(
                epoch: policy.epoch,
                usableBytes: UnifiedMemoryBudget.usableBytes(
                    capBytes: policy.capBytes, reserveBytes: policy.reserveBytes))
        } else {
            self.unifiedPolicy = nil
        }
    }

    /// Initialization can create the allocator/device, so it must happen before
    /// a transaction takes this lock. Production supplies a lazy once-only hook;
    /// native owner construction also calls this before Admission can exist.
    func prepareUsageReader() { prepareUsage() }

    func createOwner() -> OwnerState {
        createOwner(categoryIfEnabled: nil)
    }

    /// Creates an owner in `category` when the unified budget is on. With the
    /// switch off the category is ignored and the parent path runs unchanged.
    func createOwner(category: UnifiedMemoryBudget.Category) -> OwnerState {
        createOwner(categoryIfEnabled: category)
    }

    private func createOwner(categoryIfEnabled category: UnifiedMemoryBudget.Category?) -> OwnerState {
        lock.withLock {
            let owner = Owner()
            var record = Record()
            if unifiedPolicy != nil {
                record.category = category ?? .native
            }
            owners[owner] = record
            return record.state(owner)
        }
    }

    func state(for owner: Owner) -> OwnerState? {
        lock.withLock { owners[owner]?.state(owner) }
    }

    func policySnapshot() -> Policy { lock.withLock { policy } }

    @discardableResult
    func updatePolicy(_ newPolicy: Policy) -> Bool {
        lock.withLock {
            guard newPolicy.epoch > policy.epoch else { return false }
            policy = newPolicy
            if let unified = unifiedPolicy {
                unifiedPolicy = .init(
                    epoch: newPolicy.epoch,
                    usableBytes: UnifiedMemoryBudget.usableBytes(
                        capBytes: newPolicy.capBytes, reserveBytes: newPolicy.reserveBytes),
                    shares: unified.shares)
            }
            return true
        }
    }

    /// Accepts the complete native aggregate C, preserving materialized M.
    /// Every disjoint private candidate must already appear in this projection;
    /// two allocations cannot spend the same still-unmaterialized promise.
    /// Only growth requires the current policy and fresh headroom. Reductions
    /// follow native alias retirement and remain available while closing/in debt.
    @discardableResult
    func replaceCharge(
        owner: Owner, expectedRevision: Revision, expectedPolicyEpoch: UInt64,
        chargedBytes: UInt64, additionalSystemReserveBytes: UInt64 = 0
    ) throws -> OwnerState {
        prepareUsageReader()
        return try lock.withLock {
            var record = try currentRecord(owner, expectedRevision)
            guard chargedBytes >= record.materialized else { throw Refusal.invalidCoverage }
            if chargedBytes == record.charged { return record.state(owner) }
            let growing = chargedBytes > record.charged
            if growing {
                guard !record.closing else { throw Refusal.ownerClosing }
                guard expectedPolicyEpoch == policy.epoch else { throw Refusal.stalePolicy }
            }
            record.charged = chargedBytes
            record.revision = Revision()
            try install(
                record, for: owner, checkCapacity: growing,
                additionalSystemReserveBytes: additionalSystemReserveBytes)
            return record.state(owner)
        }
    }

    /// Rechecks an already held allocation permit after asynchronous setup.
    /// Unlike an unchanged charge replacement, this always verifies the current
    /// policy and fresh usage. The optional extra OS reserve is an admission-time
    /// constraint; it does not alter the policy used by ordinary runtime claims.
    func recheckCharge(
        owner: Owner, expectedRevision: Revision, expectedPolicyEpoch: UInt64,
        additionalSystemReserveBytes: UInt64 = 0
    ) throws {
        prepareUsageReader()
        try lock.withLock {
            let record = try currentRecord(owner, expectedRevision)
            guard !record.closing else { throw Refusal.ownerClosing }
            guard expectedPolicyEpoch == policy.epoch else { throw Refusal.stalePolicy }
            guard charged - materialized <= headroom(
                readUsage(), additionalSystemReserveBytes: additionalSystemReserveBytes)
            else { throw Refusal.insufficientCapacity }
            if let unifiedPolicy {
                let category = record.category ?? .native
                guard charged <= unifiedPolicy.usableBytes,
                    unifiedClassCharged[category, default: 0] <= unifiedPolicy.ceilingBytes(for: category)
                else {
                    unifiedClassRefusals[category, default: 0] = UnifiedMemoryBudget.saturatingAdd(
                        unifiedClassRefusals[category, default: 0], 1)
                    throw Refusal.insufficientCapacity
                }
            }
        }
    }

    /// Bytes usage must fall by before growing the unmaterialized total by
    /// `growthBytes` fits the headroom `replaceCharge` and `recheckCharge` admit
    /// against, with the same extra OS reserve and fresh usage. Zero when it
    /// now fits. Headroom floors at zero; this deficit does not, so usage
    /// already inside the reserve counts too. A refused owner reports it as
    /// its reclaim shortfall. Saturates on overflow.
    func capacityShortfall(
        growthBytes: UInt64, additionalSystemReserveBytes: UInt64 = 0
    ) -> UInt64 {
        prepareUsageReader()
        return lock.withLock {
            guard let needed = try? Self.add(charged - materialized, growthBytes) else {
                return .max
            }
            guard needed > 0 else { return 0 }
            // The larger of the cap-side and OS-side deficits in `headroom`.
            let usage = readUsage()
            guard let reserved = try? Self.add(needed, policy.reserveBytes),
                let used = try? Self.add(usage.activeBytes, usage.cacheBytes),
                let capDemand = try? Self.add(reserved, used),
                let systemDemand = try? Self.add(reserved, additionalSystemReserveBytes)
            else { return .max }
            return max(
                Self.subtract(capDemand, policy.capBytes),
                Self.subtract(systemDemand, usage.systemAvailableBytes))
        }
    }

    /// Records the complete owner-proven M after evaluated backing exists.
    /// This only converts an existing commitment, including while closing or in
    /// policy debt; it never grants new charge. Explicit withdrawal is separate.
    @discardableResult
    func recordMaterialization(
        owner: Owner, expectedRevision: Revision, materializedBytes: UInt64
    ) throws -> OwnerState {
        try lock.withLock {
            var record = try currentRecord(owner, expectedRevision)
            guard materializedBytes >= record.materialized,
                materializedBytes <= record.charged
            else { throw Refusal.invalidCoverage }
            if materializedBytes == record.materialized { return record.state(owner) }
            record.materialized = materializedBytes
            record.revision = Revision()
            try install(record, for: owner, checkCapacity: false)
            return record.state(owner)
        }
    }

    /// Must run before represented backing can disappear. This can create
    /// conservative debt; capacity, policy and closing cannot refuse it.
    @discardableResult
    func withdrawCoverage(owner: Owner, bytes: UInt64) throws -> OwnerState {
        try lock.withLock {
            guard var record = owners[owner] else { throw Refusal.unknownOwner }
            guard bytes <= record.materialized else { throw Refusal.invalidCoverage }
            if bytes == 0 { return record.state(owner) }
            record.materialized -= bytes
            record.revision = Revision()
            try install(record, for: owner, checkCapacity: false)
            return record.state(owner)
        }
    }

    /// Closes this generation to new charge growth. Previously reserved native
    /// allocations can still complete or retire. Charge and coverage survive
    /// until actual native children drain; neither time nor deinit refunds them.
    @discardableResult
    func retire(_ owner: Owner) -> Retirement {
        var observer: (@Sendable (Owner) -> Void)?
        let result: Retirement = lock.withLock {
            guard var record = owners[owner] else { return .alreadyRetired }
            if record.charged == 0 {
                owners.removeValue(forKey: owner)
                observer = emptyOwnerRetirementObserverForTesting
                return .retired
            }
            if !record.closing {
                record.closing = true
                record.revision = Revision()
                owners[owner] = record
            }
            return .draining(chargedBytes: record.charged, materializedBytes: record.materialized)
        }
        observer?(owner)
        return result
    }

    func snapshot() -> Snapshot {
        prepareUsageReader()
        return lock.withLock {
            let usage = readUsage()
            let outstanding = charged - materialized
            let headroom = headroom(usage)
            return Snapshot(
                policy: policy, usage: usage, ownerCount: owners.count,
                closingOwnerCount: owners.values.filter(\.closing).count,
                chargedBytes: charged, materializedBytes: materialized,
                unmaterializedBytes: outstanding,
                remainingBytes: Self.subtract(headroom, outstanding),
                commitmentDebtBytes: Self.subtract(outstanding, headroom))
        }
    }

    private func currentRecord(_ owner: Owner, _ revision: Revision) throws -> Record {
        guard let record = owners[owner] else { throw Refusal.unknownOwner }
        guard record.revision == revision else { throw Refusal.staleRevision }
        return record
    }

    /// Only this method publishes charge/coverage and aggregate changes, after
    /// all checks. Materialization and fresh admission reads share the same lock.
    private func install(
        _ record: Record, for owner: Owner, checkCapacity: Bool,
        additionalSystemReserveBytes: UInt64 = 0
    ) throws {
        guard let previous = owners[owner] else { throw Refusal.unknownOwner }
        let nextCharged = try Self.add(charged - previous.charged, record.charged)
        let nextMaterialized = try Self.add(
            materialized - previous.materialized, record.materialized)
        if checkCapacity && nextCharged - nextMaterialized > headroom(
            readUsage(), additionalSystemReserveBytes: additionalSystemReserveBytes)
        {
            throw Refusal.insufficientCapacity
        }
        if let unifiedPolicy {
            let category = record.category ?? .native
            let nextClassCharged: UInt64
            let nextClassMaterialized: UInt64
            if record.charged >= previous.charged {
                nextClassCharged = try Self.add(
                    unifiedClassCharged[category, default: 0], record.charged - previous.charged)
            } else {
                nextClassCharged = Self.subtract(
                    unifiedClassCharged[category, default: 0], previous.charged - record.charged)
            }
            if record.materialized >= previous.materialized {
                nextClassMaterialized = try Self.add(
                    unifiedClassMaterialized[category, default: 0],
                    record.materialized - previous.materialized)
            } else {
                nextClassMaterialized = Self.subtract(
                    unifiedClassMaterialized[category, default: 0],
                    previous.materialized - record.materialized)
            }
            if checkCapacity
                && (nextClassCharged > unifiedPolicy.ceilingBytes(for: category)
                    || nextCharged > unifiedPolicy.usableBytes)
            {
                unifiedClassRefusals[category, default: 0] = UnifiedMemoryBudget.saturatingAdd(
                    unifiedClassRefusals[category, default: 0], 1)
                throw Refusal.insufficientCapacity
            }
            unifiedClassCharged[category] = nextClassCharged
            unifiedClassMaterialized[category] = nextClassMaterialized
        }
        charged = nextCharged
        materialized = nextMaterialized
        if record.closing && record.charged == 0 {
            owners.removeValue(forKey: owner)
        } else {
            owners[owner] = record
        }
    }

    /// Category accounting snapshot when the default-off unified budget is on;
    /// nil with the switch off, leaving the parent ledger untouched.
    func unifiedBudgetSnapshot() -> UnifiedMemoryBudget.Snapshot? {
        lock.withLock {
            guard let unifiedPolicy else { return nil }
            let categories = UnifiedMemoryBudget.Category.allCases.map { category in
                let classCharged = unifiedClassCharged[category, default: 0]
                let classMaterialized = unifiedClassMaterialized[category, default: 0]
                let ceiling = unifiedPolicy.ceilingBytes(for: category)
                let categoryOwners = owners.values.filter { ($0.category ?? .native) == category }
                return UnifiedMemoryBudget.CategorySnapshot(
                    category: category,
                    chargedBytes: classCharged,
                    materializedBytes: classMaterialized,
                    unmaterializedBytes: Self.subtract(classCharged, classMaterialized),
                    ceilingBytes: ceiling,
                    remainingCeilingBytes: Self.subtract(ceiling, classCharged),
                    debtBytes: Self.subtract(classCharged, ceiling),
                    ownerCount: categoryOwners.count,
                    closingOwnerCount: categoryOwners.filter(\.closing).count,
                    refusalCount: unifiedClassRefusals[category, default: 0])
            }
            return UnifiedMemoryBudget.Snapshot(
                policy: unifiedPolicy,
                totalChargedBytes: charged,
                totalMaterializedBytes: materialized,
                totalUnmaterializedBytes: Self.subtract(charged, materialized),
                remainingGlobalBytes: Self.subtract(unifiedPolicy.usableBytes, charged),
                globalDebtBytes: Self.subtract(charged, unifiedPolicy.usableBytes),
                categories: categories)
        }
    }

    private func headroom(
        _ usage: Usage, additionalSystemReserveBytes: UInt64 = 0
    ) -> UInt64 {
        let (used, overflow) = usage.activeBytes.addingReportingOverflow(usage.cacheBytes)
        guard !overflow else { return 0 }
        let capRemainder = Self.subtract(policy.capBytes, used)
        let systemRemainder = Self.subtract(usage.systemAvailableBytes, additionalSystemReserveBytes)
        return Self.subtract(min(capRemainder, systemRemainder), policy.reserveBytes)
    }

    private static func add(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw Refusal.arithmeticOverflow }
        return sum
    }

    private static func subtract(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        lhs > rhs ? lhs - rhs : 0
    }
}
