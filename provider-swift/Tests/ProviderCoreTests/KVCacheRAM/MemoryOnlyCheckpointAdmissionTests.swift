import Foundation
import Testing

@testable import ProviderCore

/// RAM-only admissions: a refused or cancelled admission restores the entries
/// it tentatively evicted, and pending victims stay wired, charged and counted
/// until the admission settles.
@Suite("RAM-only admission and pending victims", .serialized)
struct MemoryOnlyCheckpointAdmissionTests {
    private let unit = 1 << 20
    private let namespace = UUID()

    private func makeBudget(for pool: MemoryOnlyCheckpointPool) -> GlobalKVCacheBudget {
        GlobalKVCacheBudget(
            capFraction: 0.9, activationReserveBytes: 0,
            memorySnapshot: { .init(total: 64 << 30, active: 0, cache: 0, systemAvailable: 64 << 30) },
            memoryOnlyPool: pool)
    }

    private func addEntry(
        _ pool: MemoryOnlyCheckpointPool, ledger: GlobalKVCacheBudget, tag: Data, bytes: Int
    ) -> Bool {
        guard let admission = pool.admit(bytes: bytes, ledger: ledger) else { return false }
        guard let region = LockedHostRegion(bytes: bytes) else {
            admission.cancel(outcome: .refusedLock)
            return false
        }
        let entry = MemoryOnlyCheckpointPool.Entry(
            region: region, admission: admission, manifestBytes: 0, segments: [], createdAt: pool.now)
        return admission.commit(key: .init(namespace: namespace, tag: tag), entry: entry)
    }

    private func fillPool(
        _ pool: MemoryOnlyCheckpointPool, ledger: GlobalKVCacheBudget, count: Int
    ) -> [Data] {
        let tags = (0..<count).map { Data("tag-\($0)".utf8) }
        for tag in tags {
            #expect(addEntry(pool, ledger: ledger, tag: tag, bytes: unit))
        }
        return tags
    }

    private func makePool() -> MemoryOnlyCheckpointPool {
        let pool = MemoryOnlyCheckpointPool(
            ttlSeconds: 1_800, ttlMode: .sliding, sweepInterval: .seconds(1_800),
            nowSeconds: { 1_000 })
        pool.setBudget(UInt64(4 * unit))
        return pool
    }

    @Test func twoRestoresProtectExpiredEntryUntilLastUnpin() throws {
        let clock = MemoryOnlyCheckpointTierTests.Clock()
        let pool = MemoryOnlyCheckpointTierTests.pool(budget: UInt64(unit), ttl: 10, clock: clock)
        defer { pool.releaseAll(reason: .unload) }
        let budget = makeBudget(for: pool)
        let tags = fillPool(pool, ledger: budget, count: 1)
        let first = try #require(pool.lookup(namespace: namespace, tags: tags))
        let second = try #require(pool.lookup(namespace: namespace, tags: tags))
        clock.advance(11)
        pool.sweepExpired()
        #expect(pool.lookup(namespace: namespace, tags: tags) == nil)
        #expect(!pool.release(bytes: UInt64(unit), reason: .shortfall))
        pool.endUse(first.entry)
        pool.setBudget(0)
        #expect(budget.processLedger.snapshot().chargedBytes == UInt64(unit))
        try second.entry.region.write(Data([1]), at: 0)
        pool.endUse(second.entry)
        pool.sweepExpired()
        #expect(pool.bytesInUse == 0)
        #expect(pool.snapshot.evictions[.lru] == 1)
        #expect(budget.processLedger.snapshot().chargedBytes == 0)
    }

    @Test func pressureAndCancellationSettlePendingVictimOnce() throws {
        let pool = makePool()
        let budget = makeBudget(for: pool)
        defer { pool.releaseAll(reason: .unload) }
        _ = fillPool(pool, ledger: budget, count: 4)
        let admission = try #require(pool.admit(bytes: unit, ledger: budget))
        pool.releaseAll(reason: .pressure)
        #expect(pool.bytesInUse == admission.bytes)
        #expect(!pool.release(bytes: admission.bytes, reason: .shortfall))
        admission.cancel(outcome: .refusedPolicy)
        #expect(pool.snapshot.evictions[.pressure] == 4)
        #expect(pool.bytesInUse == 0)
        #expect(budget.processLedger.snapshot().chargedBytes == 0)
    }

    @Test("pending victims stay wired, charged and counted, and cancel restores them")
    func pendingVictimAccountingAndCancel() throws {
        let pool = makePool()
        let budget = makeBudget(for: pool)
        defer { pool.releaseAll(reason: .unload) }
        let tags = fillPool(pool, ledger: budget, count: 4)
        let before = pool.bytesInUse
        let ledgerBefore = budget.processLedger.snapshot().chargedBytes
        #expect(before == UInt64(4 * unit))
        #expect(ledgerBefore == before)
        #expect(pool.snapshot.bytes == before)

        let admission = try #require(pool.admit(bytes: unit, ledger: budget))
        // One committed entry is moved aside as a pending victim: its wired
        // bytes and ledger charge stay counted while the new admission copies.
        #expect(pool.bytesInUse == before + admission.bytes)
        #expect(pool.snapshot.bytes == before)
        #expect(budget.processLedger.snapshot().chargedBytes == ledgerBefore + admission.bytes)
        #expect(pool.snapshot.entries == 3)

        admission.cancel(outcome: .refusedPolicy)
        #expect(pool.bytesInUse == before)
        #expect(pool.snapshot.bytes == before)
        #expect(pool.snapshot.entries == 4)
        #expect(budget.processLedger.snapshot().chargedBytes == ledgerBefore)
        #expect((pool.snapshot.evictions[.lru] ?? 0) == 0)
        let restored = pool.lookup(namespace: namespace, tags: [tags[0]])
        #expect(restored != nil)
        if let restored { pool.endUse(restored.entry) }
    }

    @Test("commit releases pending victims and keeps accounting exact")
    func commitReleasesPendingVictims() throws {
        let pool = makePool()
        let budget = makeBudget(for: pool)
        defer { pool.releaseAll(reason: .unload) }
        let tags = fillPool(pool, ledger: budget, count: 4)
        let before = pool.bytesInUse
        let ledgerBefore = budget.processLedger.snapshot().chargedBytes

        let admission = try #require(pool.admit(bytes: unit, ledger: budget))
        #expect(pool.bytesInUse == before + admission.bytes)
        #expect(budget.processLedger.snapshot().chargedBytes == ledgerBefore + admission.bytes)
        let region = try #require(LockedHostRegion(bytes: unit))
        let entry = MemoryOnlyCheckpointPool.Entry(
            region: region, admission: admission, manifestBytes: 0, segments: [], createdAt: pool.now)
        #expect(admission.commit(key: .init(namespace: namespace, tag: Data("new".utf8)), entry: entry))
        #expect(pool.bytesInUse == before)
        #expect(pool.snapshot.bytes == before)
        #expect(pool.snapshot.entries == 4)
        #expect(budget.processLedger.snapshot().chargedBytes == ledgerBefore)
        #expect(pool.snapshot.evictions[.lru] == 1)
        #expect(pool.lookup(namespace: namespace, tags: [tags[0]]) == nil)
        let survivor = pool.lookup(namespace: namespace, tags: [tags[1]])
        #expect(survivor != nil)
        if let survivor { pool.endUse(survivor.entry) }
    }

    @Test("a headroom refusal leaves held entries and their ledger charges intact")
    func headroomRefusalKeepsEntries() throws {
        let pool = makePool()
        let budget = makeBudget(for: pool)
        defer { pool.releaseAll(reason: .unload) }
        _ = fillPool(pool, ledger: budget, count: 4)
        let before = pool.bytesInUse
        let ledgerBefore = budget.processLedger.snapshot().chargedBytes
        let policy = budget.processLedger.policySnapshot()
        // Leave 1 MiB of ledger headroom: less than the pool budget of
        // headroom the admission must preserve after freeing a victim.
        #expect(budget.processLedger.updatePolicy(.init(
            epoch: policy.epoch + 1, capBytes: ledgerBefore + UInt64(unit), reserveBytes: 0)))

        #expect(pool.admit(bytes: unit, ledger: budget) == nil)
        #expect(pool.bytesInUse == before)
        #expect(pool.snapshot.bytes == before)
        #expect(pool.snapshot.entries == 4)
        #expect(budget.processLedger.snapshot().chargedBytes == ledgerBefore)
        #expect(pool.snapshot.stores[.refusedHeadroom] == 1)
        #expect((pool.snapshot.evictions[.lru] ?? 0) == 0)
    }
}
