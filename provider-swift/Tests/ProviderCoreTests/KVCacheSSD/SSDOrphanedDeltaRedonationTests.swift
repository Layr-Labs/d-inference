import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// Pure-CPU regression tests for re-donating over a delta checkpoint whose
/// parent was evicted or expired past its TTL. Both scenarios previously took
/// the `alreadyDurable` fast path via leaf-only `freshFileBytes`, either
/// dropping the fresh donation with a false `corruptDropped` increment or
/// leaving an unusable expired-parent chain on disk.
@Suite("Orphaned and expired-parent delta re-donation", .serialized)
struct SSDOrphanedDeltaRedonationTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: Int64
        init(_ seconds: Int64) { self.seconds = seconds }
        var now: Int64 { lock.withLock { seconds } }
        func set(_ value: Int64) { lock.withLock { seconds = value } }
    }

    private final class Publications: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheReadyResult] = []
        func append(_ value: PrefixCacheReadyResult) { lock.withLock { values.append(value) } }
        var snapshot: [PrefixCacheReadyResult] { lock.withLock { values } }
    }

    private static let identity = CBv2CompleteCheckpointIdentity(
        modelAggregateHash: String(repeating: "a", count: 64),
        promptContractID: String(repeating: "b", count: 64),
        buildID: String(repeating: "c", count: 64),
        numericsFingerprint: String(repeating: "d", count: 64))

    private static func manifest(tokens: [Int], position: Int) throws -> CBv2CompleteCheckpointManifest {
        CBv2CompleteCheckpointManifest(
            identity: identity, position: position, chunkSize: 256,
            prefixTokens: Array(tokens.prefix(position)), cacheSalt: "tenant-a",
            assistantCodecID: nil,
            tensors: [
                try .init(role: .keys, layer: 0, shape: [1, 1, position, 2], dtype: .float32),
                try .init(role: .values, layer: 0, shape: [1, 1, position, 2], dtype: .float32),
                try .init(role: .recurrent, layer: 1, shape: [1, 2, 2, 2], dtype: .float32),
            ],
            backendLayout: CBv2CompleteCheckpointManifest.layout)
    }

    /// Evaluates tiny test tensors explicitly on MLX CPU (zero Metal work).
    private static func cpuExport(manifest: CBv2CompleteCheckpointManifest) -> CBv2CompleteCheckpointExport {
        Device.withDefaultDevice(.cpu) {
            let arrays = manifest.tensors.enumerated().map { index, tensor in
                MLXArray(Array(repeating: Float(index + 1), count: tensor.byteCount / 4)).reshaped(tensor.shape)
            }
            eval(arrays)
            return CBv2CompleteCheckpointExport(manifest: manifest, arrays: arrays, usesProcessMemoryOwner: false)
        }
    }

    private static func seedRootAndDelta(
        tokens: [Int], clock: Clock, ttlSeconds: Int64 = 100
    ) throws -> (rootDir: URL, store: SSDHybridCheckpointStore, tag256: Data, tag512: Data, url256: URL) {
        let root = try SSDTestDirectory.parent()
            .appendingPathComponent("orphan-delta-\(UUID().uuidString)", isDirectory: true)
        let modelRoot = root.appendingPathComponent("0123456789ab", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)

        let key = SymmetricKey(size: .bits256)
        let lookupKeys = SSDLookupKeys(kek: key)
        let epoch = try SSDCacheEpochStore(root: modelRoot, binding: .init(
            modelId: "fixture-model", modelAggregateHash: identity.modelAggregateHash,
            promptContractId: identity.promptContractID, blockHashVersion: CBv2BlockHasher.version,
            blockSize: PrefixCachePolicy.blockSize,
            layoutEpoch: SSDHybridCheckpointEnvelope.layoutEpoch(
                identity: identity, backendLayout: CBv2CompleteCheckpointManifest.layout),
            keyFingerprint: "fixture-key"))

        let store = SSDHybridCheckpointStore(config: .init(
            modelId: "fixture-model", identity: identity,
            backendLayout: CBv2CompleteCheckpointManifest.layout,
            root: modelRoot, dedicatedRoot: root, epochStore: epoch,
            maxReadBytes: 16 << 20, maxStageMillis: 1000, minEffectiveTokens: 256,
            ttlSeconds: ttlSeconds, ttlMode: .fixed, strictFsync: false,
            nowSeconds: { clock.now }, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
            incrementalCheckpoints: true),
            kekKey: key, kvBudget: nil, diskBudget: SSDDiskBudget(), maxWriteBytesPerDay: 1 << 30)

        let hashes = store.hashes(tokens: tokens, scope: "tenant-a")
        let fullTag256 = lookupKeys.checkpointTag(chainHash: hashes[0], cacheSalt: "tenant-a")
        let fullTag512 = lookupKeys.checkpointTag(chainHash: hashes[1], cacheSalt: "tenant-a")
        let tag256 = Data(fullTag256.prefix(16))
        let tag512 = Data(fullTag512.prefix(16))

        let m256 = try manifest(tokens: tokens, position: 256)
        let m512 = try manifest(tokens: tokens, position: 512)
        let env256 = try SSDHybridCheckpointEnvelope(
            manifest: m256, lookupKeys: lookupKeys, maximumPlaintextBytes: 16 << 20)
        let url256 = SSDBlockStore.fileURL(root: modelRoot, tag16Hex: tag256.hexString)
        let meta256 = env256.metadata(
            tag: fullTag256, identity: identity, createdAt: 1_000,
            backendLayout: CBv2CompleteCheckpointManifest.layout)
        let written256 = try SSDBlockStore.writeStreaming(
            to: url256, metadata: meta256, kekKey: key,
            maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes, strictFsync: false) { idx in
                idx == 0 ? env256.manifestBytes : Data(count: env256.segments[idx - 1].bytes)
            }
        let header256 = try SSDBlockStore.readHeaderOnly(from: url256)
        let parent256 = SSDHybridCheckpointEnvelope.Parent(
            tag16: tag256, manifest: m256,
            commitment: lookupKeys.checkpointParentCommitmentHex(parentTag: fullTag256, parentFileIV: header256.fileIV))

        let env512 = try SSDHybridCheckpointEnvelope(
            manifest: m512, lookupKeys: lookupKeys, maximumPlaintextBytes: 16 << 20, parent: parent256)
        let url512 = SSDBlockStore.fileURL(root: modelRoot, tag16Hex: tag512.hexString)
        let meta512 = env512.metadata(
            tag: fullTag512, identity: identity, createdAt: 1_040,
            backendLayout: CBv2CompleteCheckpointManifest.layout)
        let written512 = try SSDBlockStore.writeStreaming(
            to: url512, metadata: meta512, kekKey: key,
            maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes, strictFsync: false) { idx in
                idx == 0 ? env512.manifestBytes : Data(count: env512.segments[idx - 1].bytes)
            }

        store.index.insert(tag16: tag256, fileBytes: written256, lastAccess: 1_000, parent: nil)
        store.index.insert(tag16: tag512, fileBytes: written512, lastAccess: 1_040, parent: tag256)
        return (root, store, tag256, tag512, url256)
    }

    @Test("re-donating over a delta whose parent was evicted rewrites a fresh standalone checkpoint without false corruption")
    func evictedParentDeltaRewritesCleanly() async throws {
        let tokens = (0..<513).map { $0 % 31 }
        let clock = Clock(1_045)
        let seeded = try Self.seedRootAndDelta(tokens: tokens, clock: clock)
        defer { try? FileManager.default.removeItem(at: seeded.rootDir) }
        let store = seeded.store

        // Evict parent 256 while delta 512 stays in the index with a fresh timestamp.
        try FileManager.default.removeItem(at: seeded.url256)
        _ = store.index.remove(tag16: seeded.tag256)
        #expect(store.index.freshFileBytes(tag16: seeded.tag512, now: clock.now, ttlSeconds: 100) != nil)
        #expect(store.index.chain(tag16: seeded.tag512, now: clock.now, ttlSeconds: 100) == nil)

        let published = Publications()
        store.registerReadyReceipt(requestID: .init(1), promptTokens: tokens, cacheScope: "tenant-a",
                                   callback: published.append)
        let export = Self.cpuExport(manifest: try Self.manifest(tokens: tokens, position: 512))
        let positions = await withCheckedContinuation { continuation in
            store.donate(export, requestID: .init(1), tokens: tokens, cacheSalt: "tenant-a") {
                continuation.resume(returning: $0)
            }
        }
        #expect(positions == [512])
        #expect(store.stats().filesWritten == 1)
        #expect(store.stats().corruptDropped == 0)
        #expect(store.index.chain(tag16: seeded.tag512, now: clock.now, ttlSeconds: 100)?.tags == [seeded.tag512])
        store.publishReady(requestID: .init(1), positions: positions)
        #expect(published.snapshot.last?.readyTokens == 512)
        await store.closeAndWait()
    }

    @Test("re-donating over a delta whose parent expired under fixed TTL rewrites a fresh standalone checkpoint")
    func expiredParentDeltaRewritesCleanly() async throws {
        let tokens = (0..<513).map { $0 % 31 }
        let clock = Clock(1_110)  // parent (1000) expired at 1100; leaf (1040) is still < 1140
        let seeded = try Self.seedRootAndDelta(tokens: tokens, clock: clock)
        defer { try? FileManager.default.removeItem(at: seeded.rootDir) }
        let store = seeded.store

        #expect(store.index.freshFileBytes(tag16: seeded.tag512, now: clock.now, ttlSeconds: 100) != nil)
        #expect(store.index.chain(tag16: seeded.tag512, now: clock.now, ttlSeconds: 100) == nil)

        let published = Publications()
        store.registerReadyReceipt(requestID: .init(2), promptTokens: tokens, cacheScope: "tenant-a",
                                   callback: published.append)
        let export = Self.cpuExport(manifest: try Self.manifest(tokens: tokens, position: 512))
        let positions = await withCheckedContinuation { continuation in
            store.donate(export, requestID: .init(2), tokens: tokens, cacheSalt: "tenant-a") {
                continuation.resume(returning: $0)
            }
        }
        #expect(positions == [512])
        #expect(store.stats().filesWritten == 1)
        #expect(store.stats().corruptDropped == 0)
        #expect(store.index.chain(tag16: seeded.tag512, now: clock.now, ttlSeconds: 100)?.tags == [seeded.tag512])
        store.publishReady(requestID: .init(2), positions: positions)
        #expect(published.snapshot.last?.readyTokens == 512)
        await store.closeAndWait()
    }
}
