import Foundation

/// Every RAM-only complete checkpoint of the process, across loaded models:
/// one budget, one least-recently-used order and one set of counters. Each
/// slot's `MemoryOnlyCheckpointTier` is a namespace here.
///
/// The pool yields memory before anything else does: an entry is admitted only
/// while the process ledger keeps a whole budget of headroom beyond it, and
/// entries are released on a refused memory charge, on memory pressure, before
/// a model load, before the Mac sleeps (so no hibernation image holds them), on
/// unload and at shutdown. Entries expire with the SSD tier's TTL and TTL mode:
/// sliding on reuse, or fixed from the store.
final class MemoryOnlyCheckpointPool: @unchecked Sendable {
    static let shared: MemoryOnlyCheckpointPool = {
        let pool = MemoryOnlyCheckpointPool()
        pool.heldFiles = .shared
        return pool
    }()

    /// SSD checkpoints still waiting in memory: they count here and leave with,
    /// and before, this pool's entries.
    var heldFiles: SSDHeldFiles?

    enum EvictionReason: String, CaseIterable, Sendable {
        case lru, ttl, pressure, load, shortfall, sleep, unload, shutdown
    }

    enum StoreOutcome: String, CaseIterable, Sendable {
        case stored
        /// The prefix is already held: nothing is copied, and a fixed TTL
        /// keeps counting from the first store.
        case duplicate
        case refusedBudget = "refused_budget"
        /// The donation queue was full.
        case refusedBusy = "refused_busy"
        case refusedHeadroom = "refused_headroom"
        case refusedLock = "refused_lock"
        case refusedPolicy = "refused_policy"
    }

    enum LookupOutcome: String, CaseIterable, Sendable { case hit, miss, skipped }

    struct Key: Hashable, Sendable {
        let namespace: UUID
        /// The full HMAC tag of the checkpoint's scoped prefix chain.
        let tag: Data
    }

    /// One payload segment's place in the entry's region.
    struct Segment: Sendable {
        let tensor: Int
        let offset: Int
        let regionOffset: Int
        let bytes: Int
    }

    /// The region holds the encoded manifest at offset 0, then the segments.
    /// Nothing else here is derived from the request. `release` frees the
    /// region, then refunds its ledger charge.
    final class Entry: @unchecked Sendable {
        let region: LockedHostRegion
        let manifestBytes: Int
        let segments: [Segment]
        let createdAt: Int64
        fileprivate(set) var lastUsedAt: Int64
        fileprivate(set) var useOrder: UInt64 = 0
        /// Lookups currently restoring this entry; guarded by the pool's lock.
        fileprivate var pins = 0
        private let lock = NSLock()
        private var charge: ProcessHostBufferReservation?

        init(region: LockedHostRegion, admission: Admission, manifestBytes: Int, segments: [Segment],
             createdAt: Int64) {
            self.region = region
            self.charge = admission.charge
            self.manifestBytes = manifestBytes
            self.segments = segments
            self.createdAt = createdAt
            self.lastUsedAt = createdAt
        }

        deinit { release() }

        var bytes: UInt64 { UInt64(region.length) }
        /// Bytes this entry holds in the process ledger, zero when uncharged.
        var chargedBytes: UInt64 { lock.withLock { charge?.bytes ?? 0 } }

        func release() {
            region.release()
            lock.withLock {
                defer { charge = nil }
                return charge
            }?.closeAfterDroppingBuffers()
        }
    }

    /// One entry moved out of the LRU map for an admission that is still being
    /// settled. Its region stays live, wired and charged, and its bytes stay in
    /// `bytesInUse`; commit releases it, cancel puts it back unless a release,
    /// removal, duplicate or TTL expiry took its place first.
    struct PendingEviction {
        let key: Key
        let entry: Entry
    }

    /// Room reserved for one entry while its bytes are copied in. Exactly one
    /// of `commit` or `cancel` settles it.
    final class Admission: @unchecked Sendable {
        let bytes: UInt64
        /// The ledger charge, handed to the entry.
        let charge: ProcessHostBufferReservation?
        /// A release of the whole pool while the bytes were copied in also
        /// covers this entry.
        fileprivate let releaseEpoch: UInt64
        fileprivate let evicted: [PendingEviction]
        private weak var pool: MemoryOnlyCheckpointPool?
        private let lock = NSLock()
        private var settled = false

        fileprivate init(
            bytes: UInt64, charge: ProcessHostBufferReservation?, releaseEpoch: UInt64,
            pool: MemoryOnlyCheckpointPool, evicted: [PendingEviction]
        ) {
            self.bytes = bytes
            self.charge = charge
            self.releaseEpoch = releaseEpoch
            self.evicted = evicted
            self.pool = pool
        }

        fileprivate func settle() -> Bool {
            lock.withLock {
                defer { settled = true }
                return !settled
            }
        }

        /// No entry took the charge: refund it and the room, and put back any
        /// entries the admission evicted.
        func cancel(outcome: StoreOutcome) {
            guard settle() else { return }
            charge?.closeAfterDroppingBuffers()
            guard let pool else {
                evicted.forEach { $0.entry.release() }
                return
            }
            pool.cancel(self, outcome: outcome)
        }

        /// False when a release of the whole pool came first: the entry is
        /// then dropped at once.
        @discardableResult
        func commit(key: Key, entry: Entry) -> Bool {
            guard settle(), let pool else {
                entry.release()
                evicted.forEach { $0.entry.release() }
                return false
            }
            let stored = pool.insert(entry, key: key, admission: self)
            pool.finishEvictions(evicted)
            return stored
        }
    }

    struct Snapshot: Sendable, Equatable {
        var budgetBytes: UInt64 = 0
        var bytes: UInt64 = 0
        var entries = 0
        var lookups: [LookupOutcome: UInt64] = [:]
        var hitTokens: UInt64 = 0
        var stores: [StoreOutcome: UInt64] = [:]
        var evictions: [EvictionReason: UInt64] = [:]
        /// Calls with an ordinary request's receipt; stays 0.
        var unmarkedRefusals: UInt64 = 0
    }

    let ttlSeconds: Int64
    let ttlMode: SSDPrefixCachePolicy.TTLMode
    private let nowSeconds: @Sendable () -> Int64
    private let sweepInterval: Duration
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    /// Committed entries plus admissions still copying.
    private var reservedBytes: UInt64 = 0
    /// Wired bytes of entries temporarily evicted by an unsettled admission.
    private var pendingBytes: UInt64 = 0
    private var budget: UInt64 = 0
    private var clock: UInt64 = 0
    private var releaseEpoch: UInt64 = 0
    private var lastReleaseReason = EvictionReason.pressure
    private var pendingEvictions: [ObjectIdentifier: PendingEviction] = [:]
    private var counts = Snapshot()
    private var sweepTask: Task<Void, Never>?
    private var sleepRelease: SystemSleepRelease?

    init(
        ttlSeconds: Int64 = SSDPrefixCachePolicy.ttlSeconds(),
        ttlMode: SSDPrefixCachePolicy.TTLMode = SSDPrefixCachePolicy.ttlMode(),
        sweepInterval: Duration = .seconds(60),
        nowSeconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    ) {
        self.ttlSeconds = ttlSeconds
        self.ttlMode = ttlMode
        self.sweepInterval = min(sweepInterval, .seconds(max(1, ttlSeconds)))
        self.nowSeconds = nowSeconds
    }

    deinit { sweepTask?.cancel() }

    var now: Int64 { nowSeconds() }

    // MARK: - Budget

    var budgetBytes: UInt64 { lock.withLock { budget } }
    /// Committed entries, entries still copying in, and wired pending victims
    /// all count as pinned memory.
    var bytesInUse: UInt64 { lock.withLock { reservedBytes + pendingBytes } + UInt64(heldFiles?.bytesInUse ?? 0) }

    /// The budget is a share of the serving set's KV headroom, so the servers
    /// update it at each load and unload.
    func updateBudget(
        fleetKVHeadroomBytes: UInt64, environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        setBudget(MemoryOnlyPrefixCachePolicy.budgetBytes(
            fleetKVHeadroomBytes: fleetKVHeadroomBytes, environment: environment))
        heldFiles?.setBudget(SSDHeldFilesPolicy.budgetBytes(
            fleetKVHeadroomBytes: fleetKVHeadroomBytes, environment: environment))
    }

    /// A smaller budget evicts least recently used entries down to it.
    func setBudget(_ bytes: UInt64) {
        let evicted = lock.withLock { () -> [Entry] in
            budget = bytes
            counts.budgetBytes = bytes
            return evictLocked(downTo: bytes, reason: .lru)
        }
        evicted.forEach { $0.release() }
    }

    /// Room for `bytes` inside the budget, tentatively moving least recently
    /// used entries aside for it, and the matching ledger charge. Nil when the
    /// entry is larger than the budget, the ledger can't keep a whole budget of
    /// headroom beside it, or no unpinned entry can make room. A refused or
    /// cancelled admission restores the moved entries with their charges still
    /// attached; their wired bytes stay counted until they are restored or
    /// released.
    func admit(bytes: Int, ledger: GlobalKVCacheBudget?) -> Admission? {
        guard bytes > 0, let rounded = LockedHostRegion.pageRounded(bytes) else { return nil }
        let size = UInt64(rounded)
        // Project the ledger and the victims without touching any entry, so a
        // refusal destroys nothing. Pending victims remain charged and counted.
        let projected = lock.withLock { () -> (charges: UInt64, budget: UInt64)? in
            guard let charges = admissionFeasibleLocked(size: size, ledger: ledger) else { return nil }
            return (charges, budget)
        }
        guard let projected else { return nil }
        if let ledger, !ledgerHeadroomAllows(
            size: size, projectedCharges: projected.charges, budget: projected.budget, ledger: ledger)
        {
            lock.withLock { counts.stores[.refusedHeadroom, default: 0] += 1 }
            return nil
        }

        // Move the evicted entries out of the LRU map. Their regions, charges,
        // and bytes stay live and accounted until this admission settles.
        let eviction = lock.withLock {
            () -> (pending: [PendingEviction], budget: UInt64, epoch: UInt64, ok: Bool) in
            guard admissionFeasibleLocked(size: size, ledger: ledger) != nil else {
                return ([], budget, releaseEpoch, false)
            }
            let target = budget - size
            let keys = Dictionary(uniqueKeysWithValues: entries.map { (ObjectIdentifier($0.value), $0.key) })
            let evicted = evictLocked(downTo: target, reason: .lru)
            var pending: [PendingEviction] = []
            for entry in evicted {
                guard let key = keys[ObjectIdentifier(entry)] else { continue }
                let item = PendingEviction(key: key, entry: entry)
                pendingEvictions[ObjectIdentifier(entry)] = item
                pendingBytes += entry.bytes
                pending.append(item)
            }
            guard reservedBytes <= target else {
                counts.stores[.refusedBudget, default: 0] += 1
                refreshSizeLocked()
                return (pending, budget, releaseEpoch, false)
            }
            reservedBytes += size
            refreshSizeLocked()
            return (pending, budget, releaseEpoch, true)
        }
        guard eviction.ok else {
            restorePending(eviction.pending)
            return nil
        }
        var charge: ProcessHostBufferReservation?
        if let ledger {
            charge = ledger.reserveHostBuffers(bytes: size)
            let remainingAfterReserve = ledger.processLedger.snapshot().remainingBytes
            let pendingCharges = eviction.pending.reduce(UInt64(0)) { $0 + $1.entry.chargedBytes }
            let (remainingAfterCommit, overflow) = remainingAfterReserve.addingReportingOverflow(pendingCharges)
            guard let charge, !overflow, remainingAfterCommit >= eviction.budget else {
                charge?.closeAfterDroppingBuffers()
                lock.withLock {
                    reservedBytes -= size
                    refreshSizeLocked()
                    counts.stores[.refusedHeadroom, default: 0] += 1
                }
                restorePending(eviction.pending)
                return nil
            }
        }
        return Admission(
            bytes: size, charge: charge, releaseEpoch: eviction.epoch, pool: self, evicted: eviction.pending)
    }

    /// Under the pool lock, checks budget room and projects the unpinned LRU
    /// victims without mutating. Returns the charges those victims release on
    /// commit, or nil after counting the refusal.
    private func admissionFeasibleLocked(size: UInt64, ledger: GlobalKVCacheBudget?) -> UInt64? {
        // Entries of other slots still copying in can't be evicted for it.
        let copying = reservedBytes - committedBytesLocked()
        guard budget > 0, size <= budget, copying <= budget - size else {
            counts.stores[.refusedBudget, default: 0] += 1
            return nil
        }
        // Keeping victims for a possible cancel can hold at most two budgets of
        // pinned plus reserved bytes until the admission settles.
        let live = reservedBytes + pendingBytes
        let (after, overflow) = live.addingReportingOverflow(size)
        let maxLive = budget > UInt64.max / 2 ? UInt64.max : budget * 2
        guard !overflow, after <= maxLive else {
            counts.stores[.refusedBudget, default: 0] += 1
            return nil
        }
        let target = budget - size
        guard reservedBytes > target else { return 0 }
        var planned = reservedBytes
        var charges: UInt64 = 0
        let ordered = entries.filter { $0.value.pins == 0 }
            .sorted { $0.value.useOrder < $1.value.useOrder }
        for (_, entry) in ordered {
            if planned <= target { break }
            planned -= entry.bytes
            if ledger != nil { charges += entry.chargedBytes }
        }
        guard planned <= target else {
            counts.stores[.refusedBudget, default: 0] += 1
            return nil
        }
        return charges
    }

    /// Whether the ledger can hold the new charge while victims are still
    /// charged, and keep a whole pool budget of headroom once commit releases
    /// them. Refusing here leaves every entry and charge untouched.
    private func ledgerHeadroomAllows(
        size: UInt64, projectedCharges: UInt64, budget: UInt64, ledger: GlobalKVCacheBudget
    ) -> Bool {
        let remainingBefore = ledger.processLedger.snapshot().remainingBytes
        let (withVictims, overflow) = remainingBefore.addingReportingOverflow(projectedCharges)
        guard !overflow, remainingBefore >= size, withVictims >= size else { return false }
        return withVictims - size >= budget
    }

    private func cancel(_ admission: Admission, outcome: StoreOutcome) {
        lock.withLock {
            reservedBytes -= admission.bytes
            counts.stores[outcome, default: 0] += 1
            refreshSizeLocked()
        }
        restorePending(admission.evicted)
    }

    private func takePendingLocked(_ id: ObjectIdentifier, undoLRUEviction: Bool) -> PendingEviction? {
        guard let item = pendingEvictions.removeValue(forKey: id) else { return nil }
        pendingBytes -= item.entry.bytes
        if undoLRUEviction {
            counts.evictions[.lru, default: 0] = max(0, (counts.evictions[.lru] ?? 0) - 1)
        }
        return item
    }

    /// Puts tentatively evicted entries back after a refused or cancelled
    /// admission, with their prior LRU order and their original charges, unless
    /// a release, removal, duplicate or TTL expiry took their place meanwhile.
    private func restorePending(_ pending: [PendingEviction]) {
        guard !pending.isEmpty else { return }
        let now = nowSeconds()
        let toRelease = lock.withLock { () -> [Entry] in
            var release: [Entry] = []
            var changed = false
            for item in pending {
                guard takePendingLocked(ObjectIdentifier(item.entry), undoLRUEviction: true) != nil else { continue }
                changed = true
                let expired = isExpiredLocked(item.entry, now: now)
                guard entries[item.key] == nil, !expired else {
                    let reason: EvictionReason = expired ? .ttl : .lru
                    counts.evictions[reason, default: 0] += 1
                    release.append(item.entry)
                    continue
                }
                entries[item.key] = item.entry
                reservedBytes += item.entry.bytes
            }
            if changed {
                release += evictLocked(downTo: budget, reason: .lru)
                refreshSizeLocked()
            }
            return release
        }
        toRelease.forEach { $0.release() }
    }

    /// Frees tentatively evicted entries once the admission that moved them
    /// commits. A force release or removal that already dropped one is skipped.
    private func finishEvictions(_ pending: [PendingEviction]) {
        guard !pending.isEmpty else { return }
        let released = lock.withLock { () -> [Entry] in
            var released: [Entry] = []
            for item in pending {
                guard let taken = takePendingLocked(ObjectIdentifier(item.entry), undoLRUEviction: false) else { continue }
                released.append(taken.entry)
            }
            if !released.isEmpty { refreshSizeLocked() }
            return released
        }
        released.forEach { $0.release() }
    }

    private func insert(_ entry: Entry, key: Key, admission: Admission) -> Bool {
        let (stored, dropped) = lock.withLock { () -> (Bool, [Entry]) in
            precondition(entry.bytes == admission.bytes)
            guard admission.releaseEpoch == releaseEpoch else {
                reservedBytes -= entry.bytes
                counts.evictions[lastReleaseReason, default: 0] += 1
                return (false, [entry])
            }
            clock &+= 1
            entry.useOrder = clock
            var dropped = removeLocked(key).map { [$0] } ?? []
            entries[key] = entry
            counts.stores[.stored, default: 0] += 1
            // A budget that shrank while the bytes were copied in still holds.
            dropped += evictLocked(downTo: budget, reason: .lru)
            if sweepTask == nil { sweepTask = makeSweepTask() }
            if sleepRelease == nil {
                sleepRelease = SystemSleepRelease { [weak self] in self?.releaseAll(reason: .sleep) }
            }
            return (true, dropped)
        }
        dropped.forEach { $0.release() }
        return stored
    }

    // MARK: - Lookup

    /// The first live entry among `tags`, deepest prefix first. Expired
    /// entries met on the way are released.
    func lookup(namespace: UUID, tags: [Data]) -> (tag: Data, entry: Entry)? {
        let now = nowSeconds()
        let (found, expired) = lock.withLock { () -> ((tag: Data, entry: Entry)?, [Entry]) in
            var found: (tag: Data, entry: Entry)?
            var expired: [Entry] = []
            for tag in tags {
                let key = Key(namespace: namespace, tag: tag)
                guard let entry = entries[key] else { continue }
                if !isExpiredLocked(entry, now: now) {
                    entry.pins += 1
                    found = (tag: tag, entry: entry)
                    break
                }
                if entry.pins > 0 { continue }
                _ = removeLocked(key)
                counts.evictions[.ttl, default: 0] += 1
                expired.append(entry)
            }
            if !expired.isEmpty { refreshSizeLocked() }
            return (found, expired)
        }
        expired.forEach { $0.release() }
        return found
    }

    /// Whether a live entry holds this prefix: then a donation of it copies
    /// nothing and counts as a duplicate, and counts as a use like a restore.
    func holdsDuplicate(namespace: UUID, tag: Data) -> Bool {
        let now = nowSeconds()
        let held = lock.withLock { () -> Bool in
            guard let entry = entries[Key(namespace: namespace, tag: tag)], !isExpiredLocked(entry, now: now)
            else { return false }
            counts.stores[.duplicate, default: 0] += 1
            return true
        }
        if held { touch(namespace: namespace, tag: tag) }
        return held
    }

    /// A restored entry becomes the most recently used one, and under the
    /// sliding mode its TTL restarts.
    func touch(namespace: UUID, tag: Data) {
        let now = nowSeconds()
        lock.withLock {
            guard let entry = entries[Key(namespace: namespace, tag: tag)] else { return }
            clock &+= 1
            entry.useOrder = clock
            entry.lastUsedAt = now
        }
    }

    /// Ends one lookup's protection of `entry`. Tolerates an entry already
    /// removed by a force release, and an unmatched call cannot underflow.
    func endUse(_ entry: Entry) {
        let evicted = lock.withLock { () -> [Entry] in
            guard entry.pins > 0 else { return [] }
            entry.pins -= 1
            guard entry.pins == 0, reservedBytes > budget else { return [] }
            return evictLocked(downTo: budget, reason: .lru)
        }
        evicted.forEach { $0.release() }
    }

    /// Drops one entry whose bytes no longer restore, including a pending
    /// victim an unsettled admission has not restored yet.
    func remove(namespace: UUID, tag: Data) {
        let key = Key(namespace: namespace, tag: tag)
        let removed = lock.withLock { () -> [Entry] in
            var removed: [Entry] = []
            if let entry = removeLocked(key) { removed.append(entry) }
            if let item = pendingEvictions.first(where: { $0.value.key == key })?.value,
                let taken = takePendingLocked(ObjectIdentifier(item.entry), undoLRUEviction: true)
            {
                removed.append(taken.entry)
            }
            if !removed.isEmpty { refreshSizeLocked() }
            return removed
        }
        removed.forEach { $0.release() }
    }

    // MARK: - Release

    func releaseAll(namespace: UUID, reason: EvictionReason) {
        release(reason: reason) { key, _ in key.namespace == namespace }
    }

    /// Writes the waiting SSD checkpoints that were used, off the caller's
    /// actor, before a model load takes their memory.
    func settleHeldFilesForLoad() async {
        guard let heldFiles, heldFiles.bytesInUse > 0 else { return }
        await Task.detached(priority: .userInitiated) {
            heldFiles.settleWanted(within: SSDHeldFilesPolicy.settleLimit)
        }.value
    }

    func releaseAll(reason: EvictionReason) {
        // Not before a stop: the files' key ends with the process.
        if reason == .sleep { heldFiles?.settleWanted(within: SSDHeldFilesPolicy.sleepSettleLimit) }
        heldFiles?.releaseAll(reason: reason.rawValue)
        lock.withLock {
            releaseEpoch &+= 1
            lastReleaseReason = reason
        }
        release(reason: reason) { _, _ in true }
    }

    /// Releases least recently used unpinned entries, and pending victims,
    /// until `bytes` are free, for a refused charge that this much room lets
    /// through. False when pinned entries keep it from freeing enough.
    @discardableResult
    func release(bytes requested: UInt64, reason: EvictionReason) -> Bool {
        let waiting = min(requested, UInt64(heldFiles?.bytesInUse ?? 0))
        if waiting > 0 { heldFiles?.release(bytes: Int(clamping: waiting), reason: reason.rawValue) }
        let bytes = requested - waiting
        guard bytes > 0 else { return true }
        let (evicted, covered) = lock.withLock { () -> ([Entry], Bool) in
            let committed = committedBytesLocked()
            let (reclaimable, overflow) = committed.addingReportingOverflow(pendingBytes)
            let wanted = min(bytes, overflow ? UInt64.max : reclaimable)
            var released: [Entry] = []
            var freed: UInt64 = 0
            if wanted > 0, !pendingEvictions.isEmpty {
                let ordered = pendingEvictions.values.sorted { $0.entry.useOrder < $1.entry.useOrder }
                var pendingReleased = 0
                for item in ordered {
                    guard freed < wanted,
                        let taken = takePendingLocked(ObjectIdentifier(item.entry), undoLRUEviction: true)
                    else { continue }
                    freed += taken.entry.bytes
                    released.append(taken.entry)
                    pendingReleased += 1
                }
                counts.evictions[reason, default: 0] += UInt64(pendingReleased)
            }
            if freed < wanted {
                let remaining = wanted - freed
                let evictedEntries = evictLocked(downTo: reservedBytes - remaining, reason: reason)
                freed += evictedEntries.reduce(UInt64(0)) { $0 + $1.bytes }
                released += evictedEntries
            }
            refreshSizeLocked()
            // In-flight admissions count in bytesInUse but cannot be evicted.
            return (released, freed >= bytes)
        }
        evicted.forEach { $0.release() }
        return covered
    }

    func sweepExpired() {
        let now = nowSeconds()
        release(reason: .ttl) { [self] _, entry in
            entry.pins == 0 && isExpiredLocked(entry, now: now)
        }
    }

    private func release(reason: EvictionReason, where matches: (Key, Entry) -> Bool) {
        let evicted = lock.withLock { () -> [Entry] in
            let evicted = entries.filter { matches($0.key, $0.value) }.keys.compactMap { removeLocked($0) }
            var releasedPending: [Entry] = []
            let pendingIDs = pendingEvictions.filter { matches($0.value.key, $0.value.entry) }
                .map { $0.key }
            for id in pendingIDs {
                guard let item = takePendingLocked(id, undoLRUEviction: true) else { continue }
                releasedPending.append(item.entry)
            }
            counts.evictions[reason, default: 0] += UInt64(evicted.count + releasedPending.count)
            refreshSizeLocked()
            return evicted + releasedPending
        }
        evicted.forEach { $0.release() }
    }

    private func evictLocked(downTo target: UInt64, reason: EvictionReason) -> [Entry] {
        var evicted: [Entry] = []
        while reservedBytes > target,
            let oldest = entries.filter({ $0.value.pins == 0 })
                .min(by: { $0.value.useOrder < $1.value.useOrder })?.key,
            let entry = removeLocked(oldest)
        {
            counts.evictions[reason, default: 0] += 1
            evicted.append(entry)
        }
        refreshSizeLocked()
        return evicted
    }

    private func committedBytesLocked() -> UInt64 {
        entries.values.reduce(UInt64(0)) { $0 + $1.bytes }
    }

    /// Caller holds the lock. A committed entry's bytes leave the reservation
    /// only here.
    private func removeLocked(_ key: Key) -> Entry? {
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        reservedBytes -= entry.bytes
        return entry
    }

    private func isExpiredLocked(_ entry: Entry, now: Int64) -> Bool {
        let start = ttlMode.refreshesOnHit ? entry.lastUsedAt : entry.createdAt
        return now - start >= ttlSeconds || now < start
    }

    private func refreshSizeLocked() {
        counts.entries = entries.count
        counts.bytes = committedBytesLocked() + pendingBytes
    }

    private func makeSweepTask() -> Task<Void, Never> {
        let interval = sweepInterval
        return Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                self.sweepExpired()
                let idle = self.lock.withLock { () -> Bool in
                    guard self.entries.isEmpty else { return false }
                    self.sweepTask = nil
                    return true
                }
                if idle { return }
            }
        }
    }

    // MARK: - Counters

    func recordLookup(_ outcome: LookupOutcome, hitTokens: Int = 0) {
        lock.withLock {
            counts.lookups[outcome, default: 0] += 1
            counts.hitTokens += UInt64(max(0, hitTokens))
        }
    }

    func recordStoreRefusal(_ outcome: StoreOutcome) {
        lock.withLock { counts.stores[outcome, default: 0] += 1 }
    }

    func recordUnmarkedRefusal() {
        lock.withLock { counts.unmarkedRefusals += 1 }
    }

    var snapshot: Snapshot { lock.withLock { counts } }
}
