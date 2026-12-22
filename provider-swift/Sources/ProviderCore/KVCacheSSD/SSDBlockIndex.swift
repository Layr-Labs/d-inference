// Copyright © 2026 Eigen Labs.
//
// In-RAM index over one model's on-disk DBK3 block files, plus the
// process-wide disk-budget coordinator.
//
// The index maps truncated 16-byte HMAC tags → (fileBytes, lastAccess).
// It retains metadata, not prefix payloads, between requests. Rebuilt by directory
// scan at startup — the scan IS the recovery protocol, so index and files
// can never disagree after a crash (no sidecar persistence, spec §5.1).
//
// TTL is SLIDING on hit (30-minute max, `SSDPrefixCachePolicy`): a hit
// bumps `lastAccess` AND touches the file's mtime, so recency survives a
// process restart (the scan seeds `lastAccess` from mtime). A complete
// checkpoint's touch needs a reader holding the file alone and an mtime at
// least `ttlSeconds / 30` old, so that mtime can trail `lastAccess`. Whole-root
// TTL expiry of a loaded store's file checks `lastAccess` first and persists it.
//
// Eviction is `unlink` + index removal, coordinated across models by
// `SSDDiskBudget` under one box-wide budget. LRU is the default; complete
// checkpoints can opt into measured retention priority.
// Eviction never rotates the model's cache epoch: the coordinator learns of
// a removed file through an ordinary lookup miss, and every other file it
// recorded for this provider stays valid evidence.

import Foundation
#if canImport(os)
import os
#endif

// MARK: - Per-model index

final class SSDBlockIndex: @unchecked Sendable {

    struct Entry {
        var fileBytes: Int
        /// Unix seconds of the last hit (or write). Sliding-TTL anchor.
        var lastAccess: Int64
        /// A delta's parent entry; empty until the scan resolves it.
        var parent: Data?
        let writtenAt: Int64
        let generation = UUID()
        var retention = SSDCheckpointRetentionValue()
    }

    private let lock = NSLock()
    private var entries: [Data: Entry] = [:]
    private var _totalBytes = 0

    // Shared by the budget probe and retirement, under the index lock. A
    // removal can only shrink the candidate set. Inserts, replacements and
    // touches can reorder it, so they discard both the head and the heap.
    private let reuseCandidates: Bool

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        reuseCandidates = environment["DARKBLOOM_PREFIX_CACHE_SSD_BATCH_LRU"] != "0"
    }

    private var evictionHead: OldestFirstSnapshot.Element?
    private var evictionHeap: OldestFirstSnapshot?
    // Building the heap costs several scans. Keep short bursts allocation-free.
    private static let linearVictims = 4
    private var removedHeads = 0

    private func resetEvictionOrderLocked() {
        evictionHead = nil
        evictionHeap = nil
        removedHeads = 0
    }

    func finishEvictionPass() {
        lock.withLock { resetEvictionOrderLocked() }
    }

    var count: Int {
        lock.withLock { entries.count }
    }

    var totalBytes: Int {
        lock.withLock { _totalBytes }
    }

    func usageSnapshot() -> (entries: Int, bytes: Int) {
        lock.withLock { (entries.count, _totalBytes) }
    }

    func insert(tag16: Data, fileBytes: Int, lastAccess: Int64, parent: Data? = nil, writtenAt: Int64? = nil) {
        lock.withLock {
            resetEvictionOrderLocked()
            if let old = entries[tag16] { _totalBytes -= old.fileBytes }
            entries[tag16] = Entry(fileBytes: fileBytes, lastAccess: lastAccess, parent: parent, writtenAt: writtenAt ?? lastAccess)
            _totalBytes += fileBytes
        }
    }

    func contains(tag16: Data) -> Bool {
        lock.withLock { entries[tag16] != nil }
    }

    /// Probe one complete checkpoint without scanning unrelated entries. Read
    /// size and recency together; eviction or replacement is validated again
    /// when the caller authenticates the file. A probe does not extend its TTL.
    func freshFileBytes(tag16: Data, now: Int64, ttlSeconds: Int64) -> Int? {
        lock.withLock { entries[tag16].flatMap { Self.freshBytes($0, now: now, ttlSeconds: ttlSeconds) } }
    }

    private static func freshBytes(_ entry: Entry, now: Int64, ttlSeconds: Int64) -> Int? {
        if ttlSeconds > 0, now >= entry.lastAccess {
            let (age, overflow) = now.subtractingReportingOverflow(entry.lastAccess)
            guard !overflow, age < ttlSeconds else { return nil }
        }
        return entry.fileBytes
    }

    func setParent(tag16: Data, parent: Data) { lock.withLock { entries[tag16]?.parent = parent } }

    /// The chain ending at `tag16`, root first, with its bytes, if every link
    /// is present and fresh (`ttlSeconds` 0 never expires).
    func chain(tag16: Data, now: Int64 = 0, ttlSeconds: Int64 = 0) -> (tags: [Data], bytes: Int)? {
        lock.withLock {
            var tags: [Data] = [], bytes = 0, next: Data? = tag16
            while let tag = next {
                guard tags.count < SSDCheckpointDeltaLayout.maximumChainFiles, let entry = entries[tag],
                    let size = Self.freshBytes(entry, now: now, ttlSeconds: ttlSeconds) else { return nil }
                (tags, bytes, next) = ([tag] + tags, bytes + size, entry.parent)
            }
            return (tags, bytes)
        }
    }

    @discardableResult
    func remove(tag16: Data) -> Int {
        lock.withLock {
            guard let old = entries.removeValue(forKey: tag16) else { return 0 }
            if evictionHead?.tag16 == tag16 {
                evictionHead = nil
                removedHeads += 1
            }
            _totalBytes -= old.fileBytes
            return old.fileBytes
        }
    }

    /// Longest run `k` such that tags[0..<k] are ALL present (the
    /// prefix-contiguous match rule — block j is only usable when every
    /// earlier block of the chain is present too).
    func longestRun(tags16: [Data]) -> Int {
        longestFreshRun(tags16: tags16, now: 0, ttlSeconds: 0)
    }

    /// `longestRun`, counting only blocks within their TTL (`ttlSeconds` 0
    /// never expires): a block past it is not reused before a sweep removes it.
    func longestFreshRun(tags16: [Data], now: Int64, ttlSeconds: Int64) -> Int {
        lock.withLock {
            var k = 0
            for tag in tags16 {
                guard let entry = entries[tag], Self.freshBytes(entry, now: now, ttlSeconds: ttlSeconds) != nil
                else { break }
                k += 1
            }
            return k
        }
    }

    /// Byte sizes for a contiguous run (index order = block order).
    /// nil when any tag is missing (raced an eviction — caller re-probes).
    func fileBytes(tags16: ArraySlice<Data>) -> [Int]? {
        freshFileBytes(tags16: tags16, now: 0, ttlSeconds: 0)
    }

    /// `fileBytes`, also nil when any block is past its TTL.
    func freshFileBytes(tags16: ArraySlice<Data>, now: Int64, ttlSeconds: Int64) -> [Int]? {
        lock.withLock {
            var sizes: [Int] = []
            sizes.reserveCapacity(tags16.count)
            for tag in tags16 {
                guard let entry = entries[tag], let size = Self.freshBytes(entry, now: now, ttlSeconds: ttlSeconds)
                else { return nil }
                sizes.append(size)
            }
            return sizes
        }
    }

    /// The entry's last hit or write, nil when it is not indexed.
    func lastAccess(tag16: Data) -> Int64? {
        lock.withLock { entries[tag16]?.lastAccess }
    }

    /// Sliding-TTL bump for a hit run.
    func touch(tags16: some Sequence<Data>, now: Int64) {
        lock.withLock {
            resetEvictionOrderLocked()
            for tag in tags16 {
                entries[tag]?.lastAccess = now
            }
        }
    }

    /// Tags whose last hit is older than `ttlSeconds` (0 ⇒ none expire).
    func expired(now: Int64, ttlSeconds: Int64) -> [Data] {
        guard ttlSeconds > 0 else { return [] }
        return lock.withLock {
            entries.compactMap { key, entry in
                now - entry.lastAccess >= ttlSeconds ? key : nil
            }
        }
    }

    /// Globally-oldest entry (LRU eviction candidate).
    func oldest() -> (tag16: Data, lastAccess: Int64, fileBytes: Int)? {
        lock.withLock {
            if let evictionHead { return evictionHead }
            guard !entries.isEmpty else { return nil }

            // Reuse one linear probe per victim for small budget overruns.
            if !reuseCandidates || removedHeads < Self.linearVictims {
                let candidate = entries.min {
                    if $0.value.lastAccess != $1.value.lastAccess {
                        return $0.value.lastAccess < $1.value.lastAccess
                    }
                    return $0.key.lexicographicallyPrecedes($1.key)
                }.map { (tag16: $0.key, lastAccess: $0.value.lastAccess, fileBytes: $0.value.fileBytes) }
                if reuseCandidates { evictionHead = candidate }
                return candidate
            }

            if evictionHeap == nil {
                evictionHeap = OldestFirstSnapshot(snapshotEntriesLocked())
            }
            // Reconciliation and busy-file fallback can remove non-head tags.
            while let candidate = evictionHeap?.next() {
                if entries[candidate.tag16] != nil {
                    evictionHead = candidate
                    return candidate
                }
            }
            return nil
        }
    }

    private func snapshotEntriesLocked() -> [OldestFirstSnapshot.Element] {
        entries.map { (tag16: $0.key, lastAccess: $0.value.lastAccess, fileBytes: $0.value.fileBytes) }
    }

    /// Every entry in eviction order (oldest last hit first, then
    /// lexicographic tag), produced on demand: O(n) to copy and heapify, then
    /// O(log n) per entry taken, so a walk that stops early never sorts the
    /// whole index. Only the copy holds the index lock; iteration never
    /// observes later index changes.
    func oldestFirstSnapshot() -> OldestFirstSnapshot {
        OldestFirstSnapshot(lock.withLock { snapshotEntriesLocked() })
    }

    /// Binary min-heap over a copied snapshot; see `oldestFirstSnapshot()`.
    struct OldestFirstSnapshot: Sequence, IteratorProtocol {
        typealias Element = (tag16: Data, lastAccess: Int64, fileBytes: Int)

        private var heap: [Element]

        fileprivate init(_ entries: [Element]) {
            heap = entries
            for parent in stride(from: heap.count / 2 - 1, through: 0, by: -1) {
                siftDown(from: parent)
            }
        }

        mutating func next() -> Element? {
            guard let last = heap.popLast() else { return nil }
            guard !heap.isEmpty else { return last }
            let oldest = heap[0]
            heap[0] = last
            siftDown(from: 0)
            return oldest
        }

        private mutating func siftDown(from start: Int) {
            var parent = start
            while true {
                let left = 2 * parent + 1
                guard left < heap.count else { return }
                let right = left + 1
                let child = right < heap.count && Self.precedes(heap[right], heap[left]) ? right : left
                guard Self.precedes(heap[child], heap[parent]) else { return }
                heap.swapAt(parent, child)
                parent = child
            }
        }

        /// Eviction order, the same as `oldest()`. Tags are unique keys, so the
        /// order is total and the heap yields exactly the sorted sequence.
        /// Raw-byte comparison equals `Data.lexicographicallyPrecedes` without
        /// copying each tag into a `Data.Iterator`.
        private static func precedes(_ a: Element, _ b: Element) -> Bool {
            if a.lastAccess != b.lastAccess {
                return a.lastAccess < b.lastAccess
            }
            return a.tag16.withUnsafeBytes { lhs in
                b.tag16.withUnsafeBytes { rhs in lhs.lexicographicallyPrecedes(rhs) }
            }
        }
    }

    /// Only a receipt for this exact indexed generation may train retention.
    func retentionGeneration(tag16: Data) -> UUID? {
        lock.withLock { entries[tag16]?.generation }
    }

    @discardableResult
    func creditRetention(tag16: Data, generation: UUID, savedMillis: Double, now: Int64) -> Bool {
        lock.withLock {
            guard entries[tag16]?.generation == generation else { return false }
            entries[tag16]?.retention.observe(savedMillis: savedMillis, now: now)
            return true
        }
    }

    func retentionPriority(tag16: Data, now: Int64) -> SSDEvictionPriority? {
        lock.withLock {
            guard let entry = entries[tag16] else { return nil }
            return retentionPriority(tag: tag16, entry: entry, now: now)
        }
    }

    func lowestRetentionPriority(now: Int64) -> SSDEvictionPriority? {
        lock.withLock {
            var lowest: SSDEvictionPriority?
            for (tag, entry) in entries {
                let candidate = retentionPriority(tag: tag, entry: entry, now: now)
                if lowest.map({ candidate < $0 }) ?? true { lowest = candidate }
            }
            return lowest
        }
    }

    func retentionEntries(now: Int64) -> [(tag16: Data, priority: SSDEvictionPriority)] {
        lock.withLock {
            entries.map { tag, entry in
                (tag, retentionPriority(tag: tag, entry: entry, now: now))
            }.sorted { $0.priority < $1.priority }
        }
    }

    private func retentionPriority(tag: Data, entry: Entry, now: Int64) -> SSDEvictionPriority {
        .init(probationary: entry.retention.isProbationary(writtenAt: entry.writtenAt, now: now),
            savedMillisPerByte: entry.fileBytes > 0
                ? entry.retention.value(now: now) / Double(entry.fileBytes) : 0,
            lastAccess: entry.lastAccess, tieBreak: tag.hexString)
    }

    func removeAll() {
        lock.withLock {
            resetEvictionOrderLocked()
            entries.removeAll()
            _totalBytes = 0
        }
    }

    func allTags() -> [Data] {
        lock.withLock { Array(entries.keys) }
    }
}

// MARK: - Box-wide disk budget

/// What the budget coordinator needs from a registered store: total disk
/// bytes, the age of its oldest entry, and the ability to evict it
/// (unlink + index removal).
protocol SSDEvictableStore: AnyObject, Sendable {
    var evictionRoot: URL { get }
    /// Immutable opt-in owned by the store's configuration, not a budget policy.
    var utilityRetentionEnabled: Bool { get }
    /// False once the store is closed or a different-binding successor has
    /// taken its root. It then refuses every file removal, so whole-root
    /// maintenance must not pick it to bracket one.
    var ownsEvictionRoot: Bool { get }
    var diskBytesOnDisk: Int { get }
    /// lastAccess of the store's LRU entry, or nil when empty.
    func oldestEntryAccess() -> Int64?
    /// Release temporary selection metadata even on blocked or early exits.
    func finishEvictionPass()
    /// Evict the store's single oldest entry. Returns bytes freed (0 when
    /// nothing was evicted).
    func evictOldestEntry() -> Int
    /// Drop RAM-index entries whose files were removed by whole-root
    /// maintenance (including unloaded-model accounting).
    func reconcileExternalRemovals()
    /// Bracket whole-root deletion through an active store so the unlink and
    /// the index reconciliation run under the store's own removal
    /// serialization. The epoch is not rotated and the capability stays
    /// advertised throughout.
    func performExternalDestructiveChange(_ body: () -> Void) -> Bool
    /// Retire only the named owned files, preserving the generation of survivors.
    /// Return paths actually unlinked; arbitrary external destruction uses the
    /// separate index-reconciliation method above. With `unusedSince`, a file
    /// the index saw hit after that time stays, and that hit becomes its mtime.
    func retireOwnedEntries(_ urls: [URL], unusedSince: Int64?) -> Set<String>
    func evictionPriority(now: Int64) -> SSDEvictionPriority?
    func evictLowestPriorityEntry(now: Int64) -> Int
    func retentionPriorities(urls: [URL], now: Int64) -> [String: SSDEvictionPriority]
}

extension SSDEvictableStore {
    var utilityRetentionEnabled: Bool { false }

    func evictionPriority(now: Int64) -> SSDEvictionPriority? {
        oldestEntryAccess().map {
            SSDEvictionPriority(savedMillisPerByte: 0, lastAccess: $0, tieBreak: evictionRoot.path)
        }
    }
    func evictLowestPriorityEntry(now: Int64) -> Int { evictOldestEntry() }
    func retentionPriorities(urls: [URL], now: Int64) -> [String: SSDEvictionPriority] { [:] }
}

/// Process-wide disk budget across all models, resolved by `PrefixCachePolicy`.
/// When the limit is hit, the lowest-priority entry is unlinked across every
/// registered model store until the total is back under budget. Stores without
/// utility retention supply ordinary LRU priority.
///
/// Enforcement runs only on the (serial, utility-QoS) write-behind
/// consumers, so the lock never sits on a request path.
final class SSDDiskBudget: @unchecked Sendable {

    static let shared = SSDDiskBudget()

    private let lock = NSLock()
    private var stores: [ObjectIdentifier: SSDEvictableStore] = [:]
    private var _evictions = 0

    var evictionCount: Int { lock.withLock { _evictions } }

    func register(_ store: SSDEvictableStore) {
        lock.withLock { stores[ObjectIdentifier(store)] = store }
    }

    func deregister(_ store: SSDEvictableStore) {
        lock.withLock { _ = stores.removeValue(forKey: ObjectIdentifier(store)) }
    }

    func reconcileAll() {
        lock.withLock {
            for store in stores.values { store.reconcileExternalRemovals() }
        }
    }

    /// Runs `body` under a registered store that still owns this model root
    /// and returns true. Returns nil, without running `body`, when none does:
    /// either no store is registered for the root, or every one that is has
    /// been disowned or closed and would refuse. The caller then takes the
    /// unloaded-root path, so a lingering disowned store cannot stop TTL
    /// expiry and budget eviction under its root.
    func performActiveDestructiveChange(root: URL, _ body: () -> Void) -> Bool? {
        let key = root.standardizedFileURL.resolvingSymlinksInPath().path
        return lock.withLock {
            let owners = stores.values.filter {
                $0.evictionRoot.standardizedFileURL.resolvingSymlinksInPath().path == key
                    && $0.ownsEvictionRoot
            }
            // A store refuses without running the body, so an owner that was
            // disowned since the filter simply yields to the next one.
            for store in owners where store.performExternalDestructiveChange(body) {
                return true
            }
            return nil
        }
    }

    /// nil means no active owner; an empty set means the owner removed nothing.
    func retireActiveEntries(root: URL, urls: [URL], unusedSince: Int64? = nil) -> Set<String>? {
        let key = root.standardizedFileURL.resolvingSymlinksInPath().path
        return lock.withLock {
            guard let store = stores.values.first(where: {
                $0.evictionRoot.standardizedFileURL.resolvingSymlinksInPath().path == key
                    && $0.ownsEvictionRoot
            }) else { return nil }
            return store.retireOwnedEntries(urls, unusedSince: unusedSince)
        }
    }

    /// Unloaded roots have no evidence and therefore retain ordinary LRU order.
    func retentionPriorities(root: URL, urls: [URL], now: Int64) -> [String: SSDEvictionPriority] {
        let key = root.standardizedFileURL.resolvingSymlinksInPath().path
        return lock.withLock {
            guard let owner = stores.values.first(where: {
                $0.evictionRoot.standardizedFileURL.resolvingSymlinksInPath().path == key
                    && $0.ownsEvictionRoot
            }) else { return [:] }
            return owner.retentionPriorities(urls: urls, now: now)
        }
    }

    /// Whole-root sweeps avoid grouping files or querying per-root priorities
    /// when every registered store retains the default LRU policy.
    var hasActiveUtilityRetentionStore: Bool {
        lock.withLock {
            stores.values.contains { $0.utilityRetentionEnabled && $0.ownsEvictionRoot }
        }
    }

    var totalBytes: Int {
        lock.withLock { stores.values.reduce(0) { $0 + $1.diskBytesOnDisk } }
    }

    /// Evict lowest-priority entries (across all stores) until the box-wide
    /// total is at most `budgetBytes`. Returns the number of evictions.
    @discardableResult
    func enforce(budgetBytes: Int, now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int {
        lock.withLock {
            var probed = false
            defer {
                if probed {
                    for store in stores.values { store.finishEvictionPass() }
                }
            }
            var evicted = 0
            var blockedStores: Set<ObjectIdentifier> = []
            let limit = max(0, budgetBytes)
            // Bounded: a pass either frees one entry or permanently excludes
            // one store for this enforcement call. One undeletable oldest
            // entry therefore cannot stop eviction in another store.
            while stores.values.reduce(0, { $0 + $1.diskBytesOnDisk }) > limit {
                probed = true
                var victim: SSDEvictableStore?
                var victimPriority: SSDEvictionPriority?
                for store in stores.values {
                    guard !blockedStores.contains(ObjectIdentifier(store)) else {
                        continue
                    }
                    if let priority = store.evictionPriority(now: now),
                        victimPriority.map({ priority < $0 }) ?? true {
                        victimPriority = priority
                        victim = store
                    }
                }
                guard let victim else { return evicted }
                let indexedBytesBefore = victim.diskBytesOnDisk
                guard victim.evictLowestPriorityEntry(now: now) > 0 else {
                    // Stale accounting can disappear without unlinking a file.
                    // Re-evaluate the limit after that progress, and count only
                    // actual physical evictions in both telemetry counters.
                    if victim.diskBytesOnDisk >= indexedBytesBefore {
                        blockedStores.insert(ObjectIdentifier(victim))
                    }
                    continue
                }
                evicted += 1
                _evictions += 1
            }
            return evicted
        }
    }
}
