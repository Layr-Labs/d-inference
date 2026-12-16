import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

/// Track 5 ReadyV2 anchor publication: parent positions-only rollback, gated
/// bounded full-anchor adverts, cross-request dedupe and epoch isolation.
@Suite("Track 5 prefix cache ReadyV2 adverts", .serialized)
struct Track5PrefixCacheReadyAdvertTests {
    private enum FixtureError: Error, Equatable {
        case missingBlock
    }

    private func identity() -> CBv2CompleteCheckpointIdentity {
        CBv2CompleteCheckpointIdentity(
            modelAggregateHash: "fixture-weights", promptContractID: "fixture-template",
            buildID: "fixture-build", numericsFingerprint: "fixture-numerics")
    }

    private func makeRoot(_ name: String) throws -> (root: URL, modelRoot: URL) {
        let root = try SSDTestDirectory.parent()
            .appendingPathComponent("track5-ready-\(name)-\(UUID().uuidString)", isDirectory: true)
        let modelRoot = root.appendingPathComponent("0123456789ab", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        return (root, modelRoot)
    }

    private func makeStore(
        root: URL, modelRoot: URL, readyFullAnchors: Bool,
        now: @escaping @Sendable () -> Int64 = { 1_000 },
        epochStore: SSDCacheEpochStore? = nil,
        maxReadBytes: Int = 16 << 20, maxStageMillis: Int = 1_000,
        exactBudgetAdmission: Bool = false,
        maxWriteBytesPerDay: Int = 1 << 30,
        writeBudget: SSDWriteBudget? = nil,
        writeNowSeconds: @escaping @Sendable () -> Double = { 10_000 }
    ) throws -> SSDHybridCheckpointStore {
        let store = SSDHybridCheckpointStore(
            config: .init(
                modelId: "fixture-model", identity: identity(),
                backendLayout: CBv2CompleteCheckpointManifest.layout,
                root: modelRoot, dedicatedRoot: root, epochStore: epochStore,
                maxReadBytes: maxReadBytes, maxStageMillis: maxStageMillis,
                minEffectiveTokens: 256, ttlSeconds: 3_600, strictFsync: false,
                nowSeconds: now, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
                incrementalCheckpoints: false, parallelStage: true,
                exactBudgetAdmission: exactBudgetAdmission,
                fullReadyAnchors: readyFullAnchors),
            kekKey: SymmetricKey(size: .bits256), kvBudget: nil,
            diskBudget: SSDDiskBudget(), maxWriteBytesPerDay: maxWriteBytesPerDay,
            writeBudget: writeBudget, writeNowSeconds: writeNowSeconds)
        store.scanOnDisk()
        return store
    }

    private final class Publications: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheReadyResult] = []
        func append(_ value: PrefixCacheReadyResult) { lock.withLock { values.append(value) } }
        var snapshot: [PrefixCacheReadyResult] { lock.withLock { values } }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ value: Int64) { self.value = value }
        func set(_ value: Int64) { lock.withLock { self.value = value } }
        func get() -> Int64 { lock.withLock { self.value } }
    }

    @discardableResult
    private func addAnchor(
        store: SSDHybridCheckpointStore, tokens: [Int], block: Int,
        scope: String = "tenant-a", fileBytes: Int = 64,
        lastAccess: Int64? = nil, createFile: Bool = true
    ) throws -> PrefixCacheAnchor {
        let chain = store.hashes(tokens: tokens, scope: scope)
        guard chain.indices.contains(block) else { throw FixtureError.missingBlock }
        let tag = Data(store.lookupKeys.checkpointTag(
            chainHash: chain[block], cacheSalt: scope).prefix(16))
        let url = store.fileURL(tag)
        if createFile {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0]).write(to: url)
        }
        store.index.insert(
            tag16: tag, fileBytes: fileBytes,
            lastAccess: lastAccess ?? store.config.nowSeconds())
        return PrefixCacheAnchor(
            chainHash: chain[block].hexString,
            tokenCount: UInt64((block + 1) * PrefixCachePolicy.blockSize))
    }

    private func register(
        _ store: SSDHybridCheckpointStore, id: UInt64, tokens: [Int],
        scope: String = "tenant-a"
    ) -> Publications {
        let publications = Publications()
        store.registerReadyReceipt(
            requestID: .init(id), promptTokens: tokens, cacheScope: scope,
            callback: publications.append)
        return publications
    }

    private func tokenCounts(_ result: PrefixCacheReadyResult) -> [UInt64] {
        result.readyAnchors.map(\.tokenCount)
    }

    @Test("flag off restores the parent positions-only ReadyV2 anchors")
    func flagOffPublishesOnlyPositions() throws {
        let root = try makeRoot("off")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let tokens = (0 ..< 1_025).map { $0 % 31 }
        let store = try makeStore(root: root.root, modelRoot: root.modelRoot, readyFullAnchors: false)
        defer { store.close() }
        for block in 0 ..< 4 {
            try addAnchor(store: store, tokens: tokens, block: block)
        }
        let publications = register(store, id: 1, tokens: tokens)
        store.publishReady(requestID: .init(1), positions: [512, 1_024])
        #expect(publications.snapshot.count == 1)
        #expect(tokenCounts(publications.snapshot[0]) == [512, 1_024])
        #expect(publications.snapshot[0].finalAnchor?.tokenCount == 1_024)
        #expect(publications.snapshot[0].readyTokens == 1_024)

        // Parent per-request dedupe suppresses an unchanged publication.
        store.publishReady(requestID: .init(1), positions: [512, 1_024])
        #expect(publications.snapshot.count == 1)

        // Parent accumulates newly written positions into the announced set.
        store.publishReady(requestID: .init(1), positions: [256])
        #expect(publications.snapshot.count == 2)
        #expect(tokenCounts(publications.snapshot[1]) == [256, 512, 1_024])
    }

    @Test("flag on announces the bounded full durable anchor set")
    func flagOnPublishesFullDurableSet() throws {
        let root = try makeRoot("full")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let tokens = (0 ..< 1_025).map { $0 % 31 }
        let store = try makeStore(root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true)
        defer { store.close() }
        for block in 0 ..< 4 {
            try addAnchor(store: store, tokens: tokens, block: block)
        }
        let publications = register(store, id: 1, tokens: tokens)
        // Only the deepest boundary was written by this request; the full
        // durable chain is announced.
        store.publishReady(requestID: .init(1), positions: [1_024])
        #expect(publications.snapshot.count == 1)
        #expect(tokenCounts(publications.snapshot[0]) == [256, 512, 768, 1_024])
        #expect(publications.snapshot[0].finalAnchor?.tokenCount == 1_024)
        #expect(publications.snapshot[0].readyTokens == 1_024)
    }

    @Test("flag on omits missing, expired and over-cap anchors")
    func flagOnFiltersUndurableAnchors() throws {
        let root = try makeRoot("filter")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let tokens = (0 ..< 1_025).map { $0 % 31 }
        let store = try makeStore(
            root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true,
            maxReadBytes: 0, maxStageMillis: 1_000)
        defer { store.close() }
        try addAnchor(store: store, tokens: tokens, block: 0)
        try addAnchor(store: store, tokens: tokens, block: 1, createFile: false)
        try addAnchor(store: store, tokens: tokens, block: 2, lastAccess: -3_000)
        try addAnchor(store: store, tokens: tokens, block: 3, fileBytes: (1 << 20) + 1)
        let publications = register(store, id: 1, tokens: tokens)
        store.publishReady(requestID: .init(1), positions: [1_024])
        #expect(publications.snapshot.count == 1)
        #expect(tokenCounts(publications.snapshot[0]) == [256])
    }

    @Test("cross-request dedupe suppresses within 60s and reannounces on change or interval")
    func crossRequestDedupe() throws {
        let root = try makeRoot("dedupe")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let longer = (0 ..< 1_281).map { $0 % 31 }
        let base = Array(longer.prefix(1_025))
        let clock = Clock(1_000)
        let store = try makeStore(
            root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true,
            now: { clock.get() })
        defer { store.close() }
        for block in [0, 1, 4] {
            try addAnchor(store: store, tokens: longer, block: block, lastAccess: 1_000)
        }

        let first = register(store, id: 1, tokens: base)
        store.publishReady(requestID: .init(1), positions: [512])
        #expect(first.snapshot.count == 1)
        #expect(tokenCounts(first.snapshot[0]) == [256, 512])

        clock.set(1_030)
        let suppressed = register(store, id: 2, tokens: base)
        store.publishReady(requestID: .init(2), positions: [512])
        #expect(suppressed.snapshot.isEmpty)

        clock.set(1_059)
        let stillSuppressed = register(store, id: 3, tokens: base)
        store.publishReady(requestID: .init(3), positions: [512])
        #expect(stillSuppressed.snapshot.isEmpty)

        clock.set(1_060)
        let reannounced = register(store, id: 4, tokens: base)
        store.publishReady(requestID: .init(4), positions: [512])
        #expect(reannounced.snapshot.count == 1)
        #expect(tokenCounts(reannounced.snapshot[0]) == [256, 512])

        // A growing prompt sharing the same chain key but revealing a deeper
        // durable anchor changes the set and is advertised immediately.
        let growing = register(store, id: 5, tokens: longer)
        store.publishReady(requestID: .init(5), positions: [512])
        #expect(growing.snapshot.count == 1)
        #expect(tokenCounts(growing.snapshot[0]) == [256, 512, 1_280])

        let duplicate = register(store, id: 6, tokens: longer)
        store.publishReady(requestID: .init(6), positions: [512])
        #expect(duplicate.snapshot.isEmpty)

        // Per-request dedupe is retained across the reannounce interval.
        clock.set(2_000)
        store.publishReady(requestID: .init(5), positions: [512])
        #expect(growing.snapshot.count == 1)

        let extreme = SSDPrefixCacheReadyAdvert(
            chainKey: Data([1]), epoch: "e1",
            anchors: [PrefixCacheAnchor(chainHash: String(repeating: "a", count: 64), tokenCount: 256)],
            advertisedAt: Int64.min)
        #expect(!extreme.suppresses(
            chainKey: Data([1]), epoch: "e1", anchors: extreme.anchors, now: Int64.max))
        let anchors = [PrefixCacheAnchor(chainHash: String(repeating: "a", count: 64), tokenCount: 256)]
        let record = SSDPrefixCacheReadyAdvert(
            chainKey: Data([1]), epoch: "e1", anchors: anchors, advertisedAt: 1_000)
        #expect(record.suppresses(chainKey: Data([1]), epoch: "e1", anchors: anchors, now: 1_059))
        #expect(!record.suppresses(chainKey: Data([1]), epoch: "e1", anchors: anchors, now: 1_060))
        #expect(!record.suppresses(chainKey: Data([2]), epoch: "e1", anchors: anchors, now: 1_001))
        #expect(!record.suppresses(chainKey: Data([1]), epoch: "e2", anchors: anchors, now: 1_001))
        #expect(!record.suppresses(chainKey: Data([1]), epoch: "e1", anchors: anchors, now: 999))
    }

    @Test("empty positions emits no ReadyV2 even when durable anchors exist")
    func emptyPositionsEmitsNothing() throws {
        let root = try makeRoot("empty")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let tokens = (0 ..< 1_025).map { $0 % 31 }
        let store = try makeStore(root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true)
        defer { store.close() }
        try addAnchor(store: store, tokens: tokens, block: 0)
        let publications = register(store, id: 1, tokens: tokens)
        store.publishReady(requestID: .init(1), positions: [])
        #expect(publications.snapshot.isEmpty)
        store.publishReady(requestID: .init(1), positions: [256])
        #expect(publications.snapshot.count == 1)
    }

    @Test("more than 16 durable anchors keep earliest plus deepest 15 ascending with final last")
    func boundedAnchorSelection() throws {
        let synthetic = (1 ... 20).map { value in
            PrefixCacheAnchor(
                chainHash: String(format: "%064x", value), tokenCount: UInt64(value))
        }
        let selected = SSDPrefixCacheReadyAnchorPolicy.bounded(synthetic)
        #expect(selected.count == 16)
        #expect(selected.map(\.tokenCount) == [1] + Array(6 ... 20).map(UInt64.init))
        #expect(selected.first?.tokenCount == 1)
        #expect(selected.last?.tokenCount == 20)
        #expect(zip(selected, selected.dropFirst()).allSatisfy { $0.tokenCount < $1.tokenCount })

        let root = try makeRoot("bounded")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let tokens = (0 ..< 4_353).map { $0 % 31 }
        let store = try makeStore(root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true)
        defer { store.close() }
        for block in 0 ..< 17 {
            try addAnchor(store: store, tokens: tokens, block: block)
        }
        let publications = register(store, id: 1, tokens: tokens)
        store.publishReady(requestID: .init(1), positions: [4_352])
        #expect(publications.snapshot.count == 1)
        let result = publications.snapshot[0]
        let expected = [UInt64(256)] + (2 ... 16).map { UInt64(($0 + 1) * 256) }
        #expect(tokenCounts(result) == expected)
        #expect(result.readyAnchors.count == 16)
        #expect(result.finalAnchor == result.readyAnchors.last)
        #expect(result.readyTokens == 4_352)
        #expect(zip(result.readyAnchors, result.readyAnchors.dropFirst())
            .allSatisfy { $0.tokenCount < $1.tokenCount })
    }

    @Test("epoch mismatch drops stale ReadyV2 receipts and clears the advert cache")
    func epochMismatchDrops() throws {
        let root = try makeRoot("epoch")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let binding = SSDCacheEpochStore.Binding(
            modelId: "fixture-model", modelAggregateHash: identity().modelAggregateHash,
            promptContractId: identity().promptContractID, blockHashVersion: CBv2BlockHasher.version,
            blockSize: PrefixCachePolicy.blockSize, layoutEpoch: "layout",
            keyFingerprint: "fixture-key")
        let epochStore = try SSDCacheEpochStore(root: root.modelRoot, binding: binding)
        let epoch1 = try #require(epochStore.current)
        let store = try makeStore(
            root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true,
            now: { 1_000 }, epochStore: epochStore)
        defer { store.close() }
        let tokens = (0 ..< 1_025).map { $0 % 31 }
        for block in 0 ..< 2 {
            try addAnchor(store: store, tokens: tokens, block: block, lastAccess: 1_000)
        }
        let first = register(store, id: 1, tokens: tokens)
        store.publishReady(requestID: .init(1), positions: [512])
        #expect(first.snapshot.count == 1)
        let chainKey = try #require(store.hashes(tokens: tokens, scope: "tenant-a").first)
        #expect(store.readyAdverts[chainKey]?.epoch == epoch1)

        let stale = register(store, id: 2, tokens: tokens)
        let epoch2 = try #require(epochStore.rotate())
        #expect(epoch2 != epoch1)
        store.publishReady(requestID: .init(2), positions: [512])
        #expect(stale.snapshot.isEmpty)
        #expect(store.readyAdverts.isEmpty)

        // The rotated epoch has the same durable set; it must still announce
        // because receipts and the dedupe cache never mix epochs.
        for block in 0 ..< 2 {
            try addAnchor(store: store, tokens: tokens, block: block, lastAccess: 1_000)
        }
        let fresh = register(store, id: 3, tokens: tokens)
        store.publishReady(requestID: .init(3), positions: [512])
        #expect(fresh.snapshot.count == 1)
        #expect(tokenCounts(fresh.snapshot[0]) == [256, 512])
        #expect(store.readyAdverts[chainKey]?.epoch == epoch2)

        // A receipt captured under the old epoch never emits under the new one.
        store.publishReady(requestID: .init(1), positions: [512])
        #expect(first.snapshot.count == 1)
    }

    @Test("dedupe map stays bounded to 64 chains and keeps the newest inserted chain")
    func dedupeMapBounded() throws {
        let root = try makeRoot("bounds")
        defer { try? FileManager.default.removeItem(at: root.root) }
        let clock = Clock(1_000)
        let store = try makeStore(
            root: root.root, modelRoot: root.modelRoot, readyFullAnchors: true,
            now: { clock.get() })
        defer { store.close() }
        var tokens: [Int] = []
        for chain in 0 ..< 65 {
            tokens = [10_000 + chain] + Array(1 ..< 257)
            try addAnchor(store: store, tokens: tokens, block: 0)
            let publications = register(store, id: UInt64(chain + 1), tokens: tokens)
            store.publishReady(requestID: .init(UInt64(chain + 1)), positions: [256])
            #expect(publications.snapshot.count == 1, "chain \(chain)")
        }
        #expect(store.readyAdverts.count == SSDPrefixCacheReadyAnchorPolicy.maxTrackedChains)
        let newestKey = try #require(store.hashes(tokens: tokens, scope: "tenant-a").first)
        #expect(store.readyAdverts[newestKey] != nil)

        // A clock set backwards must not evict the just-inserted chain.
        clock.set(10)
        let backwards = [10_100] + Array(1 ..< 257)
        try addAnchor(store: store, tokens: backwards, block: 0, lastAccess: 1_000)
        let publications = register(store, id: 100, tokens: backwards)
        store.publishReady(requestID: .init(100), positions: [256])
        #expect(publications.snapshot.count == 1)
        let backwardsKey = try #require(store.hashes(tokens: backwards, scope: "tenant-a").first)
        #expect(store.readyAdverts.count == SSDPrefixCacheReadyAnchorPolicy.maxTrackedChains)
        #expect(store.readyAdverts[backwardsKey] != nil)
    }
}
