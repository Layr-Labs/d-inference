// Copyright © 2026 Eigen Labs.
//
// Unit suite for the encrypted SSD KV-offload prefix cache (v0.7.5):
// HMAC name derivation (keyed + salt-scoped), DBK3 round-trip + AAD
// binding, TTL expiry sweep, box-wide LRU eviction, endurance write cap,
// corrupt-block → recompute fallback, tier mode-selection matrix,
// NO-memory-carve invariant, and staging reservation hygiene on
// success / backstop / cancel / refusal paths.
//
// Live-isolated: real files under throwaway temp dirs, real MLX arrays,
// real crypto — no mocks of the store or the cache (per the repo test
// policy). No model weights: layer shapes are tiny fixtures.

import CryptoKit
import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import ProviderCore

// MARK: - Shared fixtures

private let fixtureBlockSize = 8
private let fixtureKVHeads = 2
private let fixtureHeadDim = 8

/// Layer kinds: layer 0 full-attention (cacheable), layer 1 sliding-window
/// (never cached; adoption bound handled via the explicit config value).
private let fixtureLayerKinds: [CBv2LayerKind] = [
    CBv2LayerKind(attention: .full, headDim: fixtureHeadDim, kvHeads: fixtureKVHeads, queryHeads: 4),
    CBv2LayerKind(
        attention: .slidingWindow(4), headDim: fixtureHeadDim, kvHeads: fixtureKVHeads,
        queryHeads: 4),
]

private func tempDir(_ label: String) throws -> URL {
    let url = try SSDTestDirectory.parent()
        .appendingPathComponent("ssd-prefix-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Deterministic donation snapshot covering `tokenCount` tokens: layer 0
/// carries [1, kvHeads, tokenCount, headDim] f16 arrays whose values are a
/// function of position, layer 1 is nil (windowed).
private func fixtureSnapshots(tokenCount: Int, seed: Float = 1.0)
    -> [(keys: MLXArray, values: MLXArray, offset: Int)?]
{
    // MLX kernels need the metallib colocated with the xctest bundle
    // (same helper every MLX-touching suite uses).
    _ = LiveInferenceFixtures.ensureMetallibColocated()
    let shape = [1, fixtureKVHeads, tokenCount, fixtureHeadDim]
    let count = shape.reduce(1, *)
    let base = MLXArray(0 ..< count).reshaped(shape).asType(.float16)
    let keys = (base * seed).asType(.float16)
    let values = (base * (seed + 0.5)).asType(.float16)
    eval(keys, values)
    return [(keys: keys, values: values, offset: tokenCount), nil]
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Int64
    init(_ now: Int64) { self._now = now }
    var now: Int64 { lock.withLock { _now } }
    func advance(_ seconds: Int64) { lock.withLock { _now += seconds } }
}

private final class ReadyReceiptBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [PrefixCacheReadyResult] = []

    func append(_ value: PrefixCacheReadyResult) { lock.withLock { values.append(value) } }
    var snapshot: [PrefixCacheReadyResult] { lock.withLock { values } }

    func waitForCount(_ count: Int, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if snapshot.count >= count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return snapshot.count >= count
    }
}

private func makeCache(
    dir: URL,
    kek: SymmetricKey,
    clock: ClockBox,
    blockSize: Int = fixtureBlockSize,
    ttlSeconds: Int64 = 900,
    ttlMode: SSDPrefixCachePolicy.TTLMode = .sliding,
    adoptionBound: Int = 0,
    minEffectiveTokens: Int = fixtureBlockSize,
    maxStageBytes: Int = 1 << 30,
    maxWriteBytesPerDay: Int = 0,
    diskBudgetBytes: Int = 1 << 40,
    kvBudget: GlobalKVCacheBudget? = nil,
    diskBudget: SSDDiskBudget = SSDDiskBudget(),
    epochStore: SSDCacheEpochStore? = nil,
    build: PrefixCachePolicy.CheckpointBuild? = nil,
    maintainWholeRoot: (@Sendable () -> Void)? = nil,
    donationRecorder: any PrefixCacheDonationRecording = PrefixCacheDonationTelemetry.shared
) -> SSDPrefixCache {
    let layout = SSDBlockStore.layoutEpoch(blockSize: blockSize, layerKinds: fixtureLayerKinds)
    let config = SSDPrefixCache.Config(
        modelId: "test-model",
        promptContractID: "test-prompt-contract",
        weightHash: "test-weight-hash",
        blockSize: blockSize,
        adoptionBoundTokens: adoptionBound,
        layoutEpoch: build.map {
            PrefixCachePolicy.attentionCheckpointEpoch(build: $0, layout: layout, environment: [:], processEnvironment: [:])
        } ?? layout,
        epochStore: epochStore,
        root: dir,
        ttlSeconds: ttlSeconds,
        ttlMode: ttlMode,
        minEffectiveTokens: minEffectiveTokens,
        maxStageBytes: maxStageBytes,
        maxStageMillis: 1_000_000,
        nowSeconds: { clock.now })
    return SSDPrefixCache(
        config: config, kekKey: kek, kvBudget: kvBudget, diskBudget: diskBudget,
        maxWriteBytesPerDay: maxWriteBytesPerDay, strictFsync: false,
        diskBudgetBytes: { diskBudgetBytes },
        maintainWholeRoot: maintainWholeRoot,
        donationRecorder: donationRecorder)
}

/// Poll until the cache's index holds `count` entries (write-behind is
/// asynchronous by design).
private func waitForIndexCount(
    _ cache: SSDPrefixCache, atLeast count: Int, timeout: Duration = .seconds(20)
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if cache.index.count >= count { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return cache.index.count >= count
}

private func dbk3Files(under root: URL) -> [URL] {
    guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    else { return [] }
    return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "dbk3" }
}

private func waitForSemaphore(
    _ semaphore: DispatchSemaphore,
    timeout: DispatchTime
) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            continuation.resume(returning: semaphore.wait(timeout: timeout))
        }
    }
}

// MARK: - HMAC name derivation

@Suite("SSD prefix cache: HMAC lookup keys")
struct SSDLookupKeysTests {

    @Test("same input, different install key ⇒ different tag (T-041 leak #2 closed)")
    func keyedTags() {
        let hash = Data(SHA256.hash(data: Data("prefix".utf8)))
        let a = SSDLookupKeys(kek: SymmetricKey(size: .bits256))
        let b = SSDLookupKeys(kek: SymmetricKey(size: .bits256))
        #expect(a.tag(chainHash: hash, cacheSalt: "") != b.tag(chainHash: hash, cacheSalt: ""))
        // Deterministic under one key.
        #expect(a.tag(chainHash: hash, cacheSalt: "") == a.tag(chainHash: hash, cacheSalt: ""))
        #expect(a.tag(chainHash: hash, cacheSalt: "").count == 32)
        #expect(a.tag16(chainHash: hash, cacheSalt: "").count == 16)
    }

    @Test("salt scoping: different scopes can never share a tag; empty salt is length-prefixed")
    func saltScopedTags() {
        let keys = SSDLookupKeys(kek: SymmetricKey(size: .bits256))
        let hash = Data(SHA256.hash(data: Data("prefix".utf8)))
        let unscoped = keys.tag(chainHash: hash, cacheSalt: "")
        let scopeA = keys.tag(chainHash: hash, cacheSalt: "scope-a")
        let scopeB = keys.tag(chainHash: hash, cacheSalt: "scope-b")
        #expect(unscoped != scopeA)
        #expect(scopeA != scopeB)
        #expect(unscoped != scopeB)
        // Length-prefix unambiguity: salt "ab" ‖ hash H must not collide
        // with salt "a" ‖ ("b" prepended to H).
        let shifted = keys.tag(chainHash: Data("b".utf8) + hash, cacheSalt: "a")
        let joined = keys.tag(chainHash: hash, cacheSalt: "ab")
        #expect(shifted != joined)
    }
}

// MARK: - DBK3 codec

@Suite("SSD prefix cache: DBK3 block store")
struct SSDBlockStoreTests {

    private func fixtureMetadata(sizes: [Int]) -> SSDBlockMetadata {
        SSDBlockMetadata(
            lookupTag: String(repeating: "ab", count: 32),
            weightHash: "w-hash",
            layoutEpoch: "cbv2-frozen-full-3|native-fp|8|deadbeef",
            blockSize: 8,
            layerCount: 2,
            chunks: sizes.enumerated().map { i, _ in
                SSDBlockChunkDescriptor(
                    layerIndex: 0, tensor: i % 2, shape: [1, 2, 8, 8], dtype: "float16")
            },
            chunkPlaintextSizes: sizes,
            createdAt: 1000)
    }

    @Test("round-trip: metadata + chunks survive encrypt/decrypt byte-exactly")
    func roundTrip() throws {
        let dir = try tempDir("store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let chunks = [Data((0 ..< 256).map { UInt8($0 % 251) }), Data(repeating: 7, count: 256)]
        let metadata = fixtureMetadata(sizes: chunks.map(\.count))
        let url = SSDBlockStore.fileURL(root: dir, tag16Hex: "aabbccdd00112233445566778899eeff")
        try SSDBlockStore.write(to: url, metadata: metadata, chunks: chunks, kekKey: kek)

        let (readMeta, readChunks) = try SSDBlockStore.read(from: url, kekKey: kek)
        #expect(readMeta == metadata)
        #expect(readChunks == chunks)
        // Header-only read (index scan path).
        #expect(try SSDBlockStore.readMetadataOnly(from: url) == metadata)
        // Wrong KEK fails closed.
        #expect(throws: (any Error).self) {
            _ = try SSDBlockStore.read(from: url, kekKey: SymmetricKey(size: .bits256))
        }
    }

    @Test("legacy DBK2 bytes and pre-frozen epochs are rejected by the DBK3 tier")
    func legacyArtifactsFailClosed() throws {
        let dir = try tempDir("legacy-store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let tagHex = "aabbccdd00112233445566778899eeff"
        let url = SSDBlockStore.fileURL(root: dir, tag16Hex: tagHex)
        let chunks = [Data(repeating: 7, count: 32)]
        let metadata = SSDBlockMetadata(
            lookupTag: tagHex + String(repeating: "0", count: 32),
            weightHash: "test-weight-hash",
            layoutEpoch: "cbv2-snap-2|f16|\(fixtureBlockSize)|legacy",
            blockSize: fixtureBlockSize,
            layerCount: fixtureLayerKinds.count,
            chunks: [
                SSDBlockChunkDescriptor(
                    layerIndex: 0, tensor: 0,
                    shape: [1, fixtureKVHeads, fixtureBlockSize, fixtureHeadDim],
                    dtype: "float16")
            ],
            chunkPlaintextSizes: chunks.map(\.count),
            createdAt: 1_000)
        try SSDBlockStore.write(to: url, metadata: metadata, chunks: chunks, kekKey: kek)
        #expect(try SSDBlockStore.readMetadataOnly(from: url).layoutEpoch.hasPrefix("cbv2-snap-2|"))

        let cache = makeCache(
            dir: dir, kek: kek, clock: ClockBox(1_001), ttlSeconds: 0)
        defer { cache.close() }
        cache.scanOnDisk()
        #expect(cache.index.count == 0)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try SSDBlockStore.write(to: url, metadata: metadata, chunks: chunks, kekKey: kek)
        var dbk2 = try Data(contentsOf: url)
        dbk2[4] = 2
        dbk2[5] = 0
        try dbk2.write(to: url)
        do {
            _ = try SSDBlockStore.readMetadataOnly(from: url)
            Issue.record("DBK2 metadata unexpectedly loaded")
        } catch SSDBlockStoreError.unsupportedVersion(let version) {
            #expect(version == 2)
        } catch {
            Issue.record("DBK2 metadata failed with the wrong error: \(error)")
        }
        do {
            _ = try SSDBlockStore.read(from: url, kekKey: kek)
            Issue.record("DBK2 block unexpectedly loaded")
        } catch SSDBlockStoreError.unsupportedVersion(let version) {
            #expect(version == 2)
        } catch {
            Issue.record("DBK2 block failed with the wrong error: \(error)")
        }
        cache.scanOnDisk()
        #expect(cache.index.count == 0)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func cacheScanStopsBeforeReadingOverBudgetAndLeavesTheFileIntact() throws {
        let dir = try tempDir("header-scan-budget")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let tag = "aabbccdd00112233445566778899eeff"
        let url = SSDBlockStore.fileURL(root: dir, tag16Hex: tag)
        let cache = makeCache(dir: dir, kek: kek, clock: ClockBox(1_001))
        defer { cache.close() }
        let metadata = SSDBlockMetadata(
            lookupTag: tag + String(repeating: "0", count: 32), weightHash: "test-weight-hash",
            layoutEpoch: SSDBlockStore.layoutEpoch(blockSize: fixtureBlockSize, layerKinds: fixtureLayerKinds),
            blockSize: fixtureBlockSize, layerCount: fixtureLayerKinds.count,
            chunks: [.init(layerIndex: 0, tensor: 0, shape: [1], dtype: "float16")],
            chunkPlaintextSizes: [32], createdAt: 1_000)
        try SSDBlockStore.write(to: url, metadata: metadata, chunks: [Data(repeating: 7, count: 32)], kekKey: kek)
        cache.scanOnDisk(maximumScanHeaderBytes: 24)
        #expect(cache.index.count == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))

        var invalid = try Data(contentsOf: url)
        invalid[20] = UInt8(SSDBlockStore.exactWrappedDEKBytes - 1)
        try invalid.write(to: url)
        var reads: [Int] = []
        #expect(throws: SSDBlockStoreError.self) {
            _ = try SSDBlockStore.readHeaderOnly(from: url, beforeRead: {
                if $0 > 0 { reads.append($0) }
            })
        }
        #expect(reads == [24])
    }

    @Test("header length fields decode correctly across sizes (unaligned-safe byte decode)")
    func headerLengthFieldsDecode() throws {
        // Regression (Codex, v0.7.5 SSD review — SSDBlockStore DBK3 header
        // parsing): the wrapped-DEK / metadata / chunk-length fields are
        // parsed from sliced `Data` with no alignment guarantee. The decode
        // must be alignment-agnostic AND correct for values that exercise
        // every byte of the little-endian u16/u32 fields (including the high
        // bytes, i.e. lengths > 0xFFFF). A per-byte decoder that dropped a
        // byte, or an unaligned `load(as:)` that trapped, would fail here.
        let dir = try tempDir("store-lenfields")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        // Chunk sizes chosen to make chunkPlaintextSize / ciphertext-length
        // fields span 1-, 2-, and 3-byte magnitudes (255, 65_537, 200_003).
        let sizeMatrix: [[Int]] = [
            [1, 255],
            [65_537, 4],
            [200_003, 200_004],
        ]
        for (n, sizes) in sizeMatrix.enumerated() {
            let chunks = sizes.map { Data((0 ..< $0).map { UInt8($0 % 251) }) }
            let metadata = fixtureMetadata(sizes: sizes)
            let hex = String(format: "%032x", n) // valid 32-hex tag16
            let url = SSDBlockStore.fileURL(root: dir, tag16Hex: hex)
            try SSDBlockStore.write(to: url, metadata: metadata, chunks: chunks, kekKey: kek)

            let (readMeta, readChunks) = try SSDBlockStore.read(from: url, kekKey: kek)
            #expect(readMeta == metadata, "metadata length field mis-decoded for sizes \(sizes)")
            #expect(readChunks == chunks, "chunk length field mis-decoded for sizes \(sizes)")
            #expect(try SSDBlockStore.readMetadataOnly(from: url) == metadata)
        }
    }

    @Test("AAD binding: tampering body or metadata bytes breaks authentication")
    func tamperFailsClosed() throws {
        let dir = try tempDir("tamper")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let chunks = [Data(repeating: 3, count: 512)]
        let metadata = fixtureMetadata(sizes: [512])
        let url = SSDBlockStore.fileURL(root: dir, tag16Hex: "00112233445566778899aabbccddeeff")
        try SSDBlockStore.write(to: url, metadata: metadata, chunks: chunks, kekKey: kek)
        let original = try Data(contentsOf: url)

        // Flip one ciphertext byte (near the end = chunk body).
        var body = original
        body[body.count - 20] ^= 0xFF
        try body.write(to: url)
        #expect(throws: (any Error).self) { _ = try SSDBlockStore.read(from: url, kekKey: kek) }

        // Change a valid metadata field so header parsing succeeds and only
        // the AAD binding can reject the file during DEK unwrap.
        var meta = original
        let field = try #require(meta.range(of: Data(#""weightHash":"w-hash""#.utf8)))
        meta.replaceSubrange(field, with: Data(#""weightHash":"x-hash""#.utf8))
        try meta.write(to: url)
        #expect(try SSDBlockStore.readMetadataOnly(from: url).weightHash == "x-hash")
        do {
            _ = try SSDBlockStore.read(from: url, kekKey: kek)
            Issue.record("authenticated read accepted modified metadata")
        } catch SSDBlockStoreError.authenticationFailed(_) { }

        // Preserve the separate schema-validation rejection; it happens
        // before authentication and must not stand in for the AAD check.
        var schema = original
        let marker = try #require(schema.range(of: Data("darkbloom.kv.v3".utf8)))
        schema[marker.lowerBound] ^= 0x01
        try schema.write(to: url)
        do {
            _ = try SSDBlockStore.read(from: url, kekKey: kek)
            Issue.record("read accepted an unsupported metadata schema")
        } catch SSDBlockStoreError.malformedHeader(_) { }
    }

    @Test("layout epoch: layer-kind changes produce a different epoch (fail-closed binding)")
    func layoutEpochBinding() {
        let a = SSDBlockStore.layoutEpoch(blockSize: 8, layerKinds: fixtureLayerKinds)
        var mutated = fixtureLayerKinds
        mutated[1] = CBv2LayerKind(
            attention: .slidingWindow(8), headDim: fixtureHeadDim, kvHeads: fixtureKVHeads,
            queryHeads: 4)
        let b = SSDBlockStore.layoutEpoch(blockSize: 8, layerKinds: mutated)
        let c = SSDBlockStore.layoutEpoch(blockSize: 16, layerKinds: fixtureLayerKinds)
        #expect(a != b)
        #expect(a != c)
        #expect(a.hasPrefix("cbv2-frozen-full-3|native-fp|8|"))
    }

    @Test("atomic writer uses the exact Darkbloom-owned crash-temp grammar")
    func exactTempName() throws {
        let uuid = try #require(UUID(uuidString: "01234567-89ab-cdef-0123-456789abcdef"))
        let destination = URL(fileURLWithPath: "/tmp/ab/ab00112233445566778899aabbccddee.dbk3")
        let temp = SSDBlockStore.temporaryFileURL(for: destination, uuid: uuid)
        #expect(
            temp.lastPathComponent
                == "ab00112233445566778899aabbccddee.dbk3.darkbloom-tmp.01234567-89AB-CDEF-0123-456789ABCDEF")
        #expect(SSDBlockStore.isOwnedTempFileName(temp.lastPathComponent, fanout: "ab"))
        #expect(!SSDBlockStore.isOwnedTempFileName(
            "ab00112233445566778899aabbccddee.dbk3.darkbloom-tmp.11234567-89ab-cdef-0123-456789abcdef",
            fanout: "ab"))
        #expect(!SSDBlockStore.isOwnedTempFileName(
            "ab00112233445566778899aabbccddee.dbk3.darkbloom-tmp.21234567-89AB-cDEF-0123-456789ABCDef",
            fanout: "ab"))
    }

    @Test("startup temp sweep preserves young writes and removes stale crash orphans")
    func startupTempSweepUsesAge() throws {
        let root = try tempDir("store-temp-age").appendingPathComponent(
            "abcdefabcdef", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let destination = SSDBlockStore.fileURL(
            root: root, tag16Hex: "ab00112233445566778899aabbccddee")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stale = SSDBlockStore.temporaryFileURL(
            for: destination,
            uuid: try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")))
        let young = SSDBlockStore.temporaryFileURL(
            for: destination,
            uuid: try #require(UUID(uuidString: "11234567-89AB-CDEF-0123-456789ABCDEF")))
        try Data("stale".utf8).write(to: stale)
        try Data("young".utf8).write(to: young)
        let now: Int64 = 10_000
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(
                now - SSDBlockStore.crashTempTTLSeconds))],
            ofItemAtPath: stale.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(
                now - SSDBlockStore.crashTempTTLSeconds + 1))],
            ofItemAtPath: young.path)

        #expect(SSDBlockStore.sweepStaleTempFiles(under: root, nowSeconds: now) == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: young.path))
    }

    @Test("active cache I/O rejects symlinked root, model, and fanout paths")
    func activeSymlinkIOFailsClosed() throws {
        let parent = try tempDir("active-symlinks")
        defer { try? FileManager.default.removeItem(at: parent) }
        let fm = FileManager.default

        let realDedicated = parent.appendingPathComponent("real", isDirectory: true)
        let linkedDedicated = parent.appendingPathComponent("linked", isDirectory: true)
        try fm.createDirectory(at: realDedicated, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedDedicated, withDestinationURL: realDedicated)
        #expect(throws: (any Error).self) {
            try SSDBlockStore.prepareModelRoot(
                dedicatedRoot: linkedDedicated,
                modelRoot: linkedDedicated.appendingPathComponent("aaaaaaaaaaaa"))
        }

        let outsideModel = parent.appendingPathComponent("outside-model", isDirectory: true)
        try fm.createDirectory(at: outsideModel, withIntermediateDirectories: true)
        let modelLink = realDedicated.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
        try fm.createSymbolicLink(at: modelLink, withDestinationURL: outsideModel)
        #expect(throws: (any Error).self) {
            try SSDBlockStore.prepareModelRoot(
                dedicatedRoot: realDedicated,
                modelRoot: modelLink)
        }
        try fm.removeItem(at: modelLink)

        let modelRoot = realDedicated.appendingPathComponent("bbbbbbbbbbbb", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(
            dedicatedRoot: realDedicated,
            modelRoot: modelRoot)
        let outsideFanout = parent.appendingPathComponent("outside-fanout", isDirectory: true)
        try fm.createDirectory(at: outsideFanout, withIntermediateDirectories: true)
        let fanoutLink = modelRoot.appendingPathComponent("aa", isDirectory: true)
        try fm.createSymbolicLink(at: fanoutLink, withDestinationURL: outsideFanout)
        let url = SSDBlockStore.fileURL(
            root: modelRoot,
            tag16Hex: "aabbccdd00112233445566778899eeff")
        #expect(throws: (any Error).self) {
            try SSDBlockStore.write(
                to: url,
                metadata: fixtureMetadata(sizes: [32]),
                chunks: [Data(repeating: 1, count: 32)],
                kekKey: SymmetricKey(size: .bits256))
        }
        #expect((try fm.contentsOfDirectory(atPath: outsideFanout.path)).isEmpty)

        let cache = makeCache(
            dir: modelRoot,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000))
        defer { cache.close() }
        cache.scanOnDisk()
        #expect(cache.index.count == 0)
        let scanStatus = cache.prefixCacheModelStatus(base: PrefixCacheModelStatus(
            modelId: "test-model",
            backend: .contiguous,
            replayStrategy: .direct,
            state: .pending,
            reason: .scanPending))
        #expect(scanStatus.state == .error)
        #expect(scanStatus.reason == .scanFailed)
        let escapedFile = outsideFanout.appendingPathComponent(
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.dbk3")
        try Data("must-survive".utf8).write(to: escapedFile)
        cache.index.insert(
            tag16: Data(repeating: 0xaa, count: 16),
            fileBytes: 32,
            lastAccess: 0)
        cache.sweepExpiredEntries()
        #expect(cache.index.count == 0, "unsafe fanout must be dropped from the RAM index")
        #expect(cache.stats().ttlExpired == 0, "an invalid path is not a successful TTL deletion")
        #expect(fm.fileExists(atPath: escapedFile.path))
    }

    @Test("descriptor-relative root creation rejects a concurrent symlink replacement")
    func modelRootCreationRejectsRootSwap() throws {
        let parent = try tempDir("root-create-swap")
        defer { try? FileManager.default.removeItem(at: parent) }
        let fm = FileManager.default
        let dedicated = parent.appendingPathComponent("cache", isDirectory: true)
        let detached = parent.appendingPathComponent("detached-cache", isDirectory: true)
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        let model = dedicated.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        #expect(throws: (any Error).self) {
            try SSDBlockStore.prepareModelRoot(
                dedicatedRoot: dedicated,
                modelRoot: model,
                beforeModelCreation: {
                    try! FileManager.default.moveItem(at: dedicated, to: detached)
                    try! FileManager.default.createSymbolicLink(
                        at: dedicated,
                        withDestinationURL: outside)
                })
        }
        #expect(!fm.fileExists(
            atPath: outside.appendingPathComponent("aaaaaaaaaaaa").path))
        #expect(fm.fileExists(
            atPath: detached.appendingPathComponent("aaaaaaaaaaaa").path))
    }

    @Test("descriptor-relative active I/O cannot be redirected by a fanout symlink race")
    func activeIORenameToSymlinkRace() throws {
        struct Fixture {
            let parent: URL
            let modelRoot: URL
            let file: URL
            let outsideFile: URL
            let hook: @Sendable (SSDActiveIOOperation) -> Void
        }
        var parents: [URL] = []
        defer { for parent in parents { try? FileManager.default.removeItem(at: parent) } }
        let kek = SymmetricKey(size: .bits256)
        let tag = "aabbccdd00112233445566778899eeff"
        let originalChunk = Data(repeating: 3, count: 32)
        let outsideSentinel = Data("outside-must-remain-untouched".utf8)

        func makeFixture(_ label: String) throws -> Fixture {
            let parent = try tempDir("nofollow-\(label)")
            parents.append(parent)
            let dedicated = parent.appendingPathComponent("cache", isDirectory: true)
            let modelRoot = dedicated.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
            try SSDBlockStore.prepareModelRoot(
                dedicatedRoot: dedicated, modelRoot: modelRoot)
            let file = SSDBlockStore.fileURL(root: modelRoot, tag16Hex: tag)
            _ = try SSDBlockStore.write(
                to: file,
                metadata: fixtureMetadata(sizes: [originalChunk.count]),
                chunks: [originalChunk],
                kekKey: kek)

            let fanout = file.deletingLastPathComponent()
            let detachedFanout = modelRoot.appendingPathComponent("detached-aa")
            let outsideFanout = parent.appendingPathComponent("outside-aa", isDirectory: true)
            try FileManager.default.createDirectory(
                at: outsideFanout, withIntermediateDirectories: true)
            let outsideFile = outsideFanout.appendingPathComponent(file.lastPathComponent)
            try outsideSentinel.write(to: outsideFile)
            let hook: @Sendable (SSDActiveIOOperation) -> Void = { _ in
                try! FileManager.default.moveItem(at: fanout, to: detachedFanout)
                try! FileManager.default.createSymbolicLink(
                    at: fanout, withDestinationURL: outsideFanout)
            }
            return Fixture(
                parent: parent,
                modelRoot: modelRoot,
                file: file,
                outsideFile: outsideFile,
                hook: hook)
        }

        let readFixture = try makeFixture("read")
        let (readMetadata, readChunks) = try SSDBlockStore.read(
            from: readFixture.file,
            kekKey: kek,
            beforeOperation: readFixture.hook)
        #expect(readMetadata.weightHash == "w-hash")
        #expect(readChunks == [originalChunk])
        #expect(try Data(contentsOf: readFixture.outsideFile) == outsideSentinel)

        let writeFixture = try makeFixture("write")
        _ = try SSDBlockStore.write(
            to: writeFixture.file,
            metadata: fixtureMetadata(sizes: [48]),
            chunks: [Data(repeating: 9, count: 48)],
            kekKey: kek,
            beforeOperation: writeFixture.hook)
        #expect(try Data(contentsOf: writeFixture.outsideFile) == outsideSentinel)

        let touchFixture = try makeFixture("touch")
        let outsideDate = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes(
            [.modificationDate: outsideDate],
            ofItemAtPath: touchFixture.outsideFile.path)
        SSDBlockStore.setAttributesIfSafe(
            [.modificationDate: Date(timeIntervalSince1970: 9_000)],
            at: touchFixture.file,
            under: touchFixture.modelRoot,
            beforeOperation: touchFixture.hook)
        let untouchedDate = try touchFixture.outsideFile.resourceValues(
            forKeys: [.contentModificationDateKey]).contentModificationDate
        #expect(untouchedDate == outsideDate)

        let deleteFixture = try makeFixture("delete")
        #expect(SSDBlockStore.removeItemIfSafe(
            at: deleteFixture.file,
            under: deleteFixture.modelRoot,
            beforeOperation: deleteFixture.hook))
        #expect(try Data(contentsOf: deleteFixture.outsideFile) == outsideSentinel)
    }
}

// MARK: - Production gate

@Suite("SSD prefix cache: production gate")
struct SSDPrefixCacheModeTests {

    @Test("SSD defaults on and the single local kill switch disables it")
    func gateMatrix() {
        #expect(PrefixCachePolicy.isGloballyEnabled(environment: [:]))
        #expect(PrefixCachePolicy.isGloballyEnabled(
            environment: ["DARKBLOOM_PREFIX_CACHE": "1"]))
        #expect(!PrefixCachePolicy.isGloballyEnabled(
            environment: ["DARKBLOOM_PREFIX_CACHE": "0"]))
        #expect(!PrefixCachePolicy.isGloballyEnabled(
            environment: ["DARKBLOOM_PREFIX_CACHE": "banana"]))
    }

    @Test("test root is isolated and requires the ephemeral-key gate")
    func isolatedTestRoot() throws {
        let root = try tempDir("factory-test-root").standardizedFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = [
            "DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1",
            SSDPrefixCacheFactory.testRootEnvironmentKey: root.path,
        ]
        #expect(SSDPrefixCacheFactory.cacheRootDirectory(environment: raw) == root)
        #expect(SSDPrefixCacheFactory.forceEphemeralKey(environment: raw))
        var persistent = raw
        persistent["DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY"] = "1"
        #expect(!SSDPrefixCacheFactory.forceEphemeralKey(environment: persistent))
        #expect(SSDPrefixCacheFactory.cacheRootDirectory(environment: persistent) == root)
        persistent.removeValue(forKey: "DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL")
        #expect(SSDPrefixCacheFactory.cacheRootDirectory(environment: persistent) != root)
        #expect(!SSDPrefixCacheFactory.forceEphemeralKey(environment: persistent))
        #expect(!SSDPrefixCacheFactory.forceEphemeralKey(environment: ["DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY": "1"]))
        #expect(
            SSDPrefixCacheFactory.cacheDirectory(
                modelId: "isolated-model",
                environment: raw
            ).deletingLastPathComponent() == root)
        #expect(
            SSDPrefixCacheFactory.cacheRootDirectory(environment: [
                SSDPrefixCacheFactory.testRootEnvironmentKey: root.path
            ]) != root)
    }

    @Test("durable-byte stage estimate is positive, conservative, and wire-bounded")
    func durableStageEstimate() {
        #expect(SSDPrefixCachePolicy.estimatedStageMillis(bytes: 1) == 1)
        #expect(SSDPrefixCachePolicy.estimatedStageMillisDouble(bytes: 1) > 0)
        #expect(SSDPrefixCachePolicy.estimatedStageMillisDouble(bytes: Int.max)
            == PrefixCacheReadyResult.maxStageMs)
    }

    @Test("box-wide disk budget: env override wins; default follows half of free space")
    func diskBudgetResolver() {
        let gib = 1_073_741_824
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(
                environment: ["DARKBLOOM_PREFIX_CACHE_DISK_GB": "5"], freeBytes: 100 * gib)
                == 5 * gib)
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(
                environment: ["DARKBLOOM_PREFIX_CACHE_DISK_GB": "150"], freeBytes: 10 * gib)
                == 150 * gib)
        // Large volumes are no longer limited by a fixed 100 GiB ceiling.
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: 800 * gib)
                == 400 * gib)
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: 200 * gib)
                == 100 * gib)
        // The automatic budget follows currently available space.
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: 100 * gib)
                == 50 * gib)
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: 10 * gib)
                == 5 * gib)
        // Unknown capacity keeps a conservative bounded fallback.
        #expect(PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: nil) == 20 * gib)
        #expect(PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: 0) == 1)
        #expect(PrefixCachePolicy.ssdDiskBudgetBytes(environment: [:], freeBytes: Int.max) == Int.max / 2)
        // Existing cache bytes restore the volume baseline so the budget does not shrink as it fills.
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(
                environment: [:], freeBytes: 100 * gib, existingCacheBytes: 50 * gib)
                == 75 * gib)
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(
                environment: ["DARKBLOOM_PREFIX_CACHE_DISK_GB": "5"], freeBytes: 100 * gib,
                existingCacheBytes: 50 * gib)
                == 5 * gib)
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(
                environment: [:], freeBytes: 100 * gib, existingCacheBytes: -50 * gib)
                == 50 * gib)
        // Malformed env degrades to the default (never crashes, never 0).
        #expect(
            PrefixCachePolicy.ssdDiskBudgetBytes(
                environment: ["DARKBLOOM_PREFIX_CACHE_DISK_GB": "inf"], freeBytes: 100 * gib)
                == 50 * gib)
    }

    @Test("SSD knobs: TTL is capped at 30 minutes; write cap parses; stage gates parse")
    func ssdKnobs() {
        #expect(SSDPrefixCachePolicy.defaultTTLSeconds == 1_800)
        // Default equals maximum: the env can shorten the TTL, never extend it.
        #expect(SSDPrefixCachePolicy.maxTTLSeconds == SSDPrefixCachePolicy.defaultTTLSeconds)
        #expect(SSDPrefixCachePolicy.ttlSeconds(environment: [:]) == 1_800)
        #expect(
            SSDPrefixCachePolicy.ttlSeconds(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS": "300"]) == 300)
        #expect(
            SSDPrefixCachePolicy.ttlSeconds(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS": "900"]) == 900)
        #expect(
            SSDPrefixCachePolicy.ttlSeconds(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS": "1800"]) == 1_800)
        // Raising past the maximum or disabling the TTL both fall back to
        // the default.
        #expect(
            SSDPrefixCachePolicy.ttlSeconds(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS": "1801"]) == 1_800)
        #expect(
            SSDPrefixCachePolicy.ttlSeconds(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS": "86400"]) == 1_800)
        #expect(
            SSDPrefixCachePolicy.ttlSeconds(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS": "0"]) == 1_800)
        #expect(
            SSDPrefixCachePolicy.maxWriteBytesPerDay(environment: [:])
                == 4_000 * 1_000_000_000)
        #expect(
            SSDPrefixCachePolicy.maxWriteBytesPerDay(
                environment: ["DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY": "0"]) == 0)
        #expect(SSDPrefixCachePolicy.minEffectiveTokens(environment: [:]) == 1024)
        #expect(SSDPrefixCachePolicy.maxStageBytes(environment: [:]) == 1024 * 1_048_576)
        #expect(SSDPrefixCachePolicy.maxStageMillis(environment: [:]) == 1000)
        #expect(SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: 0)
            == 20 * 1_073_741_824)
        #expect(SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: 1_995_165_736_960)
            == 20 * 1_073_741_824)
        #expect(SSDPrefixCachePolicy.lowDiskFloorBytes(volumeCapacityBytes: Int.max)
            == 20 * 1_073_741_824)
    }
}

@Suite("SSD prefix cache: metadata planning")
struct SSDPrefixCacheMetadataPlanningTests {
    @Test("RAM probe respects replay and byte caps without reading or pinning files",
          arguments: [(0, 16), (8, 8), (16, 0)])
    func metadataProbe(adoptionBound: Int, expectedSaved: Int) throws {
        let dir = try tempDir("metadata")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let cache = makeCache(
            dir: dir, kek: kek, clock: ClockBox(10_000),
            adoptionBound: adoptionBound, maxStageBytes: 250)
        defer { cache.close() }
        let tokens = Array(0 ... 64)
        let hasher = CBv2BlockHasher(
            blockSize: fixtureBlockSize, promptContractID: "test-prompt-contract", scopeID: "scope")
        let keys = SSDLookupKeys(kek: kek)
        for hash in hasher.chainHashes(tokens: tokens) {
            // Metadata can outlive a file. A probe must remain advisory and
            // leave authentication, reservations and hit accounting to stage.
            cache.index.insert(
                tag16: keys.tag16(chainHash: hash, cacheSalt: "scope"),
                fileBytes: 100, lastAccess: 10_000)
        }
        #expect(cache.estimatedPrefillTokensSaved(
            promptTokens: tokens, cacheScope: "scope") == expectedSaved)
        #expect(cache.estimatedPrefillTokensSaved(
            promptTokens: tokens, cacheScope: "different-scope") == 0)
        #expect(cache.estimatedPrefillTokensSaved(
            promptTokens: [0], cacheScope: "scope") == 0)
        #expect(cache.index.count == 8)
        #expect(cache.bytesInUse == 0)
        #expect(cache.stats().corruptDropped == 0)
        #expect(cache.stats().hits == 0)
        cache.close()
        #expect(cache.estimatedPrefillTokensSaved(
            promptTokens: tokens, cacheScope: "scope") == 0)
    }
}

// MARK: - Donate / stage / adopt lifecycle

@Suite("SSD prefix cache: donation, staging, adoption", .serialized)
struct SSDPrefixCacheLifecycleTests {

    private let tokenCount = 64  // 8 whole blocks at blockSize 8

    private func donateFixture(
        _ cache: SSDPrefixCache, tokens: [Int], salt: String? = nil, seed: Float = 1.0
    ) {
        cache.donate(
            tokens: tokens,
            snapshots: fixtureSnapshots(tokenCount: tokens.count, seed: seed),
            layerKinds: fixtureLayerKinds,
            cacheSalt: salt)
    }

    @Test("donate writes encrypted per-block files, dedupes re-donation, frees RAM")
    func donateWritesAndDedupes() async throws {
        let dir = try tempDir("donate")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: kek, clock: clock)
        defer { cache.close() }

        let tokens = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: tokens)
        #expect(await waitForIndexCount(cache, atLeast: 8), "write-behind never landed")
        await cache.waitForWritesForTesting()
        #expect(cache.index.count == 8)
        let files = dbk3Files(under: dir)
        #expect(files.count == 8)
        // RAM discipline: nothing resident after donation.
        #expect(cache.bytesInUse == 0)

        // No raw chain hashes anywhere on disk (filenames are HMAC tags).
        let hasher = CBv2BlockHasher(
            blockSize: fixtureBlockSize, promptContractID: "test-prompt-contract")
        let chainHexes = hasher.chainHashes(tokens: tokens).map { SSDLookupKeys.hex($0) }
        for file in files {
            for hex in chainHexes {
                #expect(!file.lastPathComponent.contains(hex.prefix(16)))
            }
        }

        // Re-donating the identical prefix writes nothing new.
        let written = cache.stats().blocksWritten
        donateFixture(cache, tokens: tokens)
        await cache.waitForWritesForTesting()
        #expect(cache.stats().blocksWritten == written)
        #expect(dbk3Files(under: dir).count == 8)

        // A one-block extension writes ONLY the tail block.
        donateFixture(cache, tokens: Array(0 ..< (tokenCount + fixtureBlockSize)))
        #expect(await waitForIndexCount(cache, atLeast: 9))
        #expect(dbk3Files(under: dir).count == 9)
    }

    @Test("restart warmth: a FRESH cache over the same dir scans, stages, and adopts byte-exactly")
    func restartWarmthRoundTrip() async throws {
        let dir = try tempDir("warmth")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)

        let writer = makeCache(dir: dir, kek: kek, clock: clock)
        donateFixture(writer, tokens: tokens)
        #expect(await waitForIndexCount(writer, atLeast: 8))
        writer.close()

        // "Restart": new instance, same dir + install key; index rebuilt by scan.
        let reader = makeCache(dir: dir, kek: kek, clock: clock)
        defer { reader.close() }
        reader.scanOnDisk()
        #expect(reader.index.count == 8)

        // Stage for a prompt extending the donated prefix.
        let prompt = tokens + Array(1000 ..< 1004)
        let staged = await reader.stage(requestID: "req-1", promptTokens: prompt, cacheScope: "")
        #expect(staged.staged)
        #expect(reader.bytesInUse > 0)

        // Engine-side synchronous lookup hits the staging map.
        let hit = reader.lookup(tokens: prompt, layerKinds: fixtureLayerKinds, cacheSalt: nil)
        let (matched, prefix) = try #require(hit)
        #expect(reader.stats().tokensSaved == 0, "lookup M is not terminal saved-prefill truth")
        reader.recordPrefillTokensSaved(7)
        #expect(reader.stats().tokensSaved == 7)
        #expect(matched == tokenCount)  // 8 whole blocks
        #expect(prefix.count == 2)
        #expect(prefix[1] == nil)  // windowed layer never cached
        let adopted = try #require(prefix[0])
        #expect(adopted.offset == matched)
        #expect(adopted.keys.shape == [1, fixtureKVHeads, matched, fixtureHeadDim])

        // Byte-exact vs the donor arrays (the exactness invariant).
        let donor = fixtureSnapshots(tokenCount: tokens.count)[0]!
        let keyDelta = abs(
            adopted.keys.asType(.float32)
                - donor.keys[.ellipsis, 0 ..< matched, 0...].asType(.float32)
        ).max().item(Float.self)
        let valueDelta = abs(
            adopted.values.asType(.float32)
                - donor.values[.ellipsis, 0 ..< matched, 0...].asType(.float32)
        ).max().item(Float.self)
        #expect(keyDelta == 0)
        #expect(valueDelta == 0)

        // endAdoption (the engine's balanced release) drains the staging map.
        reader.endAdoption(tokens: prompt, matched: matched, cacheSalt: nil)
        #expect(reader.bytesInUse == 0)
        // Backstop after the fact is a no-op.
        reader.completeStaging(requestID: "req-1")
        #expect(reader.stats().hits == 1)
    }

    @Test("an update between save and reuse starts cold; the same build after a restart does not",
          arguments: ["none", "program", "metallib", "macOS"])
    func updateBetweenSaveAndReuse(changed: String) async throws {
        let dir = try tempDir("update-\(changed)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)
        // The local API's own scope: the same key at both starts.
        let key = LocalEndpoint.generateToken()
        func scope() -> String { LocalCacheScope.scope(authToken: key, environment: [:]) }
        func build(_ program: Character, _ metallib: Character, _ os: String) -> PrefixCachePolicy.CheckpointBuild {
            .init(binary: String(repeating: program, count: 64),
                  metallib: String(repeating: metallib, count: 64), osVersion: os)
        }
        let saved = build("a", "b", "27.2")
        let loaded = build(changed == "program" ? "c" : "a", changed == "metallib" ? "c" : "b",
                           changed == "macOS" ? "27.3" : "27.2")

        let writer = makeCache(dir: dir, kek: kek, clock: clock, build: saved)
        writer.donate(tokens: tokens, snapshots: fixtureSnapshots(tokenCount: tokens.count),
                      layerKinds: fixtureLayerKinds, cacheSalt: scope())
        #expect(await waitForIndexCount(writer, atLeast: 8))
        writer.close()

        let reader = makeCache(dir: dir, kek: kek, clock: clock, build: loaded)
        defer { reader.close() }
        reader.scanOnDisk()
        let staged = await reader.stage(requestID: "after", promptTokens: tokens + [999], cacheScope: scope())
        #expect(staged.staged == (changed == "none"))
        #expect(reader.index.count == (changed == "none" ? 8 : 0))
    }

    @Test("real SSD hit and miss p95 stay inside the configured stage deadline")
    func stageLatencyGate() async throws {
        let dir = try tempDir("latency")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: kek, clock: clock)
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)
        let hitPrompt = tokens + [999]
        donateFixture(cache, tokens: tokens)
        #expect(await waitForIndexCount(cache, atLeast: 8))

        var missSamples: [Duration] = []
        for index in 0 ..< 50 {
            let started = ContinuousClock.now
            let result = await cache.stage(
                requestID: "miss-\(index)",
                promptTokens: Array(10_000 ..< (10_000 + tokenCount)) + [index],
                cacheScope: "")
            missSamples.append(started.duration(to: ContinuousClock.now))
            #expect(!result.staged)
            #expect(result.disposition == .missAbsent)
        }

        var hitSamples: [Duration] = []
        for index in 0 ..< 20 {
            let started = ContinuousClock.now
            let result = await cache.stage(
                requestID: "hit-\(index)", promptTokens: hitPrompt, cacheScope: "")
            hitSamples.append(started.duration(to: ContinuousClock.now))
            #expect(result.staged)
            let hit = try #require(
                cache.lookup(tokens: hitPrompt, layerKinds: fixtureLayerKinds, cacheSalt: nil))
            cache.endAdoption(tokens: hitPrompt, matched: hit.matched, cacheSalt: nil)
            cache.completeStaging(requestID: "hit-\(index)")
        }

        missSamples.sort()
        hitSamples.sort()
        let missP95 = missSamples[47]
        let hitP95 = hitSamples[18]
        let policyDeadline = Duration.milliseconds(
            Int64(SSDPrefixCachePolicy.maxStageMillis(environment: [:])))
        print("SSD stage latency: miss_p95=\(missP95) hit_p95=\(hitP95) deadline=\(policyDeadline)")
        #expect(missP95 < policyDeadline)
        #expect(hitP95 < policyDeadline)
    }

    @Test("salt isolation on disk: scoped donation is unfindable by other scopes")
    func saltIsolation() async throws {
        let dir = try tempDir("salt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: kek, clock: clock)
        defer { cache.close() }

        let tokens = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: tokens, salt: "scope-a")
        #expect(await waitForIndexCount(cache, atLeast: 8))

        let prompt = tokens + [9999]
        #expect(!(await cache.stage(requestID: "r-unscoped", promptTokens: prompt, cacheScope: "")).staged)
        #expect(!(await cache.stage(requestID: "r-b", promptTokens: prompt, cacheScope: "scope-b")).staged)
        #expect((await cache.stage(requestID: "r-a", promptTokens: prompt, cacheScope: "scope-a")).staged)
        // And the staged entry only resolves under the donor's salt.
        #expect(cache.lookup(tokens: prompt, layerKinds: fixtureLayerKinds, cacheSalt: nil) == nil)
        let hit = cache.lookup(
            tokens: prompt, layerKinds: fixtureLayerKinds, cacheSalt: "scope-a")
        #expect(hit != nil)
        if hit != nil {
            cache.endAdoption(tokens: prompt, matched: hit!.matched, cacheSalt: "scope-a")
        }
        cache.completeStaging(requestID: "r-a")
    }

    @Test("corrupt block: auth failure ⇒ file deleted, index dropped, recompute fallback")
    func corruptBlockFallsBack() async throws {
        let dir = try tempDir("corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        // High benefit floor (7 blocks) so corruption forces total fallback
        // (reads fail at block 1, so no shorter run can ever satisfy it) —
        // while the 8-block donation still clears the per-donation gate
        // (floor = bound 0 + 56 < 64 donated tokens).
        let cache = makeCache(
            dir: dir, kek: kek, clock: clock,
            minEffectiveTokens: tokenCount - fixtureBlockSize)
        defer { cache.close() }

        let tokens = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: tokens)
        #expect(await waitForIndexCount(cache, atLeast: 8))

        // Flip a byte in every block file (deterministic total corruption).
        for file in dbk3Files(under: dir) {
            var bytes = try Data(contentsOf: file)
            bytes[bytes.count - 10] ^= 0xFF
            try bytes.write(to: file)
        }
        let prompt = tokens + [12345]
        let staged = await cache.stage(requestID: "r-c", promptTokens: prompt, cacheScope: "")
        #expect(!staged.staged, "corrupt blocks must fall back to recompute, not stage")
        #expect(staged.disposition == .missCorrupt)
        #expect(cache.stats().corruptDropped >= 1)
        // The poisoned file was deleted and de-indexed.
        #expect(cache.index.count < 8)
        #expect(cache.bytesInUse == 0)
    }

    @Test("TTL: expired entries are swept (files unlinked) and never adopted")
    func ttlExpirySweep() async throws {
        let dir = try tempDir("ttl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: kek, clock: clock, ttlSeconds: 900)
        defer { cache.close() }

        let tokens = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: tokens)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        // Index publication can precede the writer's final maintenance sweep.
        // Finish that write-behind job before advancing this test's clock;
        // otherwise two sweeps race across the assertions below.
        await cache.waitForWritesForTesting()

        // Cross the 15-minute TTL, then sweep (the write path + periodic
        // task call exactly this).
        clock.advance(901)
        cache.sweepExpiredEntries()
        #expect(cache.index.count == 0)
        #expect(dbk3Files(under: dir).isEmpty)
        #expect(cache.stats().ttlExpired == 8)
        // Nothing left to adopt.
        let prompt = tokens + [1]
        let expiredResult = await cache.stage(
            requestID: "r-t", promptTokens: prompt, cacheScope: "")
        #expect(!expiredResult.staged)
        #expect(expiredResult.disposition == .missAbsent)
    }

    @Test("TTL slides on hit: a staged (hit) entry survives what an untouched one doesn't")
    func ttlSlidesOnHit() async throws {
        let dir = try tempDir("ttl-slide")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: kek, clock: clock, ttlSeconds: 900)
        defer { cache.close() }

        let hot = Array(0 ..< tokenCount)
        let cold = Array(5000 ..< (5000 + tokenCount))
        donateFixture(cache, tokens: hot, seed: 1.0)
        donateFixture(cache, tokens: cold, seed: 2.0)
        #expect(await waitForIndexCount(cache, atLeast: 16))

        // 600 s later, HIT the hot prefix (stage bumps lastAccess).
        clock.advance(600)
        #expect((await cache.stage(requestID: "r-hot", promptTokens: hot + [7], cacheScope: "")).staged)
        cache.completeStaging(requestID: "r-hot")

        // 600 s more: the cold prefix (1,200 s idle) expires; the hot one
        // (600 s since its hit) survives.
        clock.advance(600)
        cache.sweepExpiredEntries()
        #expect(cache.index.count == 8)
        #expect((await cache.stage(requestID: "r-hot2", promptTokens: hot + [8], cacheScope: "")).staged)
        cache.completeStaging(requestID: "r-hot2")
        #expect(!(await cache.stage(requestID: "r-cold", promptTokens: cold + [9], cacheScope: "")).staged)
    }

    @Test("TTL fixed: a hit leaves an entry's age at its write, so it expires with an untouched one")
    func fixedTTLIgnoresHits() async throws {
        let dir = try tempDir("ttl-fixed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, ttlSeconds: 900,
                              ttlMode: .fixed)
        defer { cache.close() }

        let hot = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: hot, seed: 1.0)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()
        let written = try dbk3Files(under: dir).map {
            try #require($0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }

        // A hit and a re-donation 600 s later refresh neither the index nor a file.
        clock.advance(600)
        #expect((await cache.stage(requestID: "r-hot", promptTokens: hot + [7], cacheScope: "")).staged)
        cache.completeStaging(requestID: "r-hot")
        donateFixture(cache, tokens: hot + Array(100 ..< 108), seed: 1.0)
        await cache.waitForWritesForTesting()
        let reused = try dbk3Files(under: dir).filter { url in
            written.contains(try #require(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate))
        }
        #expect(reused.count == 8, "the first eight blocks keep their write times")

        // 301 s more: 901 s after the write, the hit entry is gone as an untouched one would be.
        clock.advance(301)
        cache.sweepExpiredEntries()
        #expect(!(await cache.stage(requestID: "r-hot2", promptTokens: hot + [8], cacheScope: "")).staged)
    }

    @Test("TTL mode: unset or sliding slides; fixed and any other value fix the TTL at the write")
    func ttlModeParses() {
        let key = SSDPrefixCachePolicy.ttlModeEnvironmentFlag
        #expect(key == "DARKBLOOM_SSD_KV_TTL_MODE")
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [:]) == .sliding)
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [key: ""]) == .sliding)
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [key: " Sliding "]) == .sliding)
        for value in ["fixed", "FIXED", "slide", "0", "off"] {
            #expect(SSDPrefixCachePolicy.ttlMode(environment: [key: value]) == .fixed, "\(value)")
        }
    }

    @Test("attention TTL: a block past its TTL is not staged, whether or not the expiry sweep ran",
          arguments: [899, 900, 901], [false, true])
    func ttlStageBeforeSweepCharacterization(age: Int, sweepFirst: Bool) async throws {
        try await Device.withDefaultDevice(.cpu) {
            #expect(Device.defaultDevice().deviceType == .cpu)
            let parent = try SSDTestDirectory.parent()
            let dir = parent.appendingPathComponent("ssd-idle-boundary-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            defer {
                do { try FileManager.default.removeItem(at: dir) }
                catch { Issue.record("attention expiry fixture cleanup failed: \(error)") }
            }
            let clock = ClockBox(10_000)
            let cache = makeCache(dir: dir, kek: SymmetricKey(size: .bits256), clock: clock,
                ttlSeconds: 900, maintainWholeRoot: {})
            do {
                let tokens = Array(0 ..< tokenCount)
                donateFixture(cache, tokens: tokens)
                await cache.waitForWritesForTesting()
                try #require(cache.index.count == 8, "donation setup must publish every fixture block")
                try #require(cache.index.oldest()?.lastAccess == 10_000)
                let files = dbk3Files(under: dir)
                try #require(files.count == 8)
                let ciphertext = try files.map { try Data(contentsOf: $0) }
                try #require(cache.bytesInUse == 0)

                // No background tasks are started. The completed writer cannot
                // race this injected clock or perform a delayed expiry sweep.
                clock.advance(Int64(age))
                let expired = age >= 900
                #expect(cache.index.expired(now: clock.now, ttlSeconds: 900).count == (expired ? 8 : 0))
                if sweepFirst { cache.sweepExpiredEntries() }
                let expectedStage = !expired
                let prompt = tokens + [999]
                let result = await cache.stage(requestID: "idle-boundary", promptTokens: prompt, cacheScope: "")
                // The stage plan counts only blocks within their TTL, so the
                // cutoff holds before the sweep removes them.
                #expect(result.staged == expectedStage)
                if expectedStage {
                    let matched: Int = try {
                        let hit = try #require(cache.lookup(tokens: prompt, layerKinds: fixtureLayerKinds, cacheSalt: nil))
                        let actual = try #require(hit.prefix[0])
                        let expected = try #require(fixtureSnapshots(tokenCount: tokenCount)[0])
                        #expect(hit.matched == tokenCount)
                        #expect(actual.offset == tokenCount)
                        #expect(actual.keys.asType(.float32).asArray(Float.self).map(\.bitPattern)
                            == expected.keys.asType(.float32).asArray(Float.self).map(\.bitPattern))
                        #expect(actual.values.asType(.float32).asArray(Float.self).map(\.bitPattern)
                            == expected.values.asType(.float32).asArray(Float.self).map(\.bitPattern))
                        return hit.matched
                    }()
                    // Only the scalar matched count escapes the borrowed arrays.
                    cache.endAdoption(tokens: prompt, matched: matched, cacheSalt: nil)
                    #expect(cache.index.oldest()?.lastAccess == clock.now)
                    #expect(cache.index.expired(now: clock.now, ttlSeconds: 900).isEmpty)
                    for (file, original) in zip(files, ciphertext) {
                        let retained = try Data(contentsOf: file)
                        #expect(retained == original)
                    }
                } else {
                    #expect(result.disposition == .missAbsent)
                    // Only the sweep removes them; the refused stage leaves them alone.
                    #expect(cache.index.count == (sweepFirst ? 0 : 8))
                    #expect(dbk3Files(under: dir).count == (sweepFirst ? 0 : 8))
                }
                cache.completeStaging(requestID: "idle-boundary")
                #expect(cache.bytesInUse == 0)
            } catch {
                await cache.closeAndWait()
                throw error
            }
            await cache.closeAndWait()
            #expect(cache.bytesInUse == 0)
        }
    }

    @Test("LRU eviction at the box-wide budget: oldest-by-last-hit unlinked first")
    func lruEvictionAtBudget() async throws {
        let dir = try tempDir("lru")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let budget = SSDDiskBudget()
        let cache = makeCache(dir: dir, kek: kek, clock: clock, diskBudget: budget)
        defer { cache.close() }

        let old = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: old, seed: 1.0)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        let perBlockBytes = cache.index.totalBytes / 8

        clock.advance(60)  // the second prefix is strictly newer
        let fresh = Array(9000 ..< (9000 + tokenCount))
        donateFixture(cache, tokens: fresh, seed: 2.0)
        #expect(await waitForIndexCount(cache, atLeast: 16))

        // Synthetic tiny budget: room for 8 blocks ⇒ the 8 OLDEST (the
        // entire older prefix — strictly older lastAccess) are unlinked.
        // (Evicting only part of the older prefix would be
        // nondeterministic: its blocks share one lastAccess, and any
        // surviving prefix-contiguous run could still stage.)
        budget.enforce(budgetBytes: perBlockBytes * 8)
        #expect(cache.index.totalBytes <= perBlockBytes * 8)
        #expect(cache.stats().evictions >= 8)
        // The NEWER prefix must still be fully adoptable; the older one not.
        #expect((await cache.stage(requestID: "r-new", promptTokens: fresh + [1], cacheScope: "")).staged)
        cache.completeStaging(requestID: "r-new")
        #expect(!(await cache.stage(requestID: "r-old", promptTokens: old + [1], cacheScope: "")).staged)
    }

    private func fixtureBinding() -> SSDCacheEpochStore.Binding {
        SSDCacheEpochStore.Binding(
            modelId: "test-model",
            modelAggregateHash: "test-weight-hash",
            promptContractId: "test-prompt-contract",
            blockHashVersion: CBv2BlockHasher.version,
            blockSize: fixtureBlockSize,
            layoutEpoch: SSDBlockStore.layoutEpoch(
                blockSize: fixtureBlockSize, layerKinds: fixtureLayerKinds),
            keyFingerprint: String(repeating: "e", count: 64))
    }

    private func waitForCapability(_ cache: SSDPrefixCache) async throws -> PrefixCacheV2Capability {
        for _ in 0 ..< 200 {
            if let advertised = cache.prefixCacheV2Capability() { return advertised }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(cache.prefixCacheV2Capability())
    }

    @Test("active capacity eviction keeps the epoch and the surviving prefix reusable")
    func activeEvictionKeepsEpoch() async throws {
        let dir = try tempDir("active-epoch-eviction")
        defer { try? FileManager.default.removeItem(at: dir) }
        let binding = fixtureBinding()
        let epochStore = try SSDCacheEpochStore(root: dir, binding: binding)
        let originalEpoch = try #require(epochStore.current)
        let clock = ClockBox(10_000)
        let budget = SSDDiskBudget()
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: clock,
            diskBudget: budget,
            epochStore: epochStore)
        defer { cache.close() }
        cache.startBackgroundTasks(sweepIntervalSeconds: 3_600)
        let original = try await waitForCapability(cache)
        #expect(original.cacheEpoch == originalEpoch)
        #expect(cache.takeNextPrefixCacheV2Sequence(expectedEpoch: originalEpoch) == 1)

        let old = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: old, seed: 1.0)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        let perBlockBytes = cache.index.totalBytes / 8
        clock.advance(60)
        let fresh = Array(9000 ..< (9000 + tokenCount))
        donateFixture(cache, tokens: fresh, seed: 2.0)
        #expect(await waitForIndexCount(cache, atLeast: 16))

        // Box-wide enforcement evicts the whole older prefix one victim at a
        // time. Each victim used to mint a fresh epoch; none may now.
        budget.enforce(budgetBytes: perBlockBytes * 8)
        #expect(cache.index.totalBytes <= perBlockBytes * 8)
        #expect(cache.stats().evictions >= 8)
        #expect(epochStore.current == originalEpoch)
        #expect(try SSDCacheEpochStore(root: dir, binding: binding).current == originalEpoch)
        #expect(cache.prefixCacheV2Capability()?.cacheEpoch == originalEpoch)
        #expect(cache.takeNextPrefixCacheV2Sequence(expectedEpoch: originalEpoch) == 2)
        // The evicted prefix misses; the surviving prefix still stages under
        // the same epoch the coordinator recorded it with.
        #expect(!(await cache.stage(requestID: "r-old", promptTokens: old + [1], cacheScope: "")).staged)
        #expect((await cache.stage(requestID: "r-new", promptTokens: fresh + [1], cacheScope: "")).staged)
        cache.completeStaging(requestID: "r-new")
    }

    @Test("TTL sweep and corrupt-block removal keep the epoch and the capability published")
    func sweepAndCorruptDropKeepEpoch() async throws {
        let dir = try tempDir("epoch-sweep-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let binding = fixtureBinding()
        let epochStore = try SSDCacheEpochStore(root: dir, binding: binding)
        let originalEpoch = try #require(epochStore.current)
        let clock = ClockBox(10_000)
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: clock,
            ttlSeconds: 900,
            epochStore: epochStore)
        defer { cache.close() }
        cache.startBackgroundTasks(sweepIntervalSeconds: 3_600)
        let original = try await waitForCapability(cache)
        #expect(cache.takeNextPrefixCacheV2Sequence(expectedEpoch: originalEpoch) == 1)

        let old = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: old, seed: 1.0)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        clock.advance(60)
        let fresh = Array(9000 ..< (9000 + tokenCount))
        donateFixture(cache, tokens: fresh, seed: 2.0)
        #expect(await waitForIndexCount(cache, atLeast: 16))

        // Exactly the older prefix crosses the sliding TTL.
        clock.advance(840)
        cache.sweepExpiredEntries()
        #expect(cache.stats().ttlExpired == 8)
        #expect(cache.index.count == 8)
        #expect(epochStore.current == originalEpoch)
        #expect(cache.prefixCacheV2Capability() == original)
        #expect(cache.takeNextPrefixCacheV2Sequence(expectedEpoch: originalEpoch) == 2)
        #expect(!(await cache.stage(requestID: "r-old", promptTokens: old + [1], cacheScope: "")).staged)

        // Corrupt one surviving block: the reader drops that file and falls
        // back cold or short, still without touching the epoch.
        let survivor = try #require(dbk3Files(under: dir).first)
        var bytes = try Data(contentsOf: survivor)
        bytes[bytes.count - 10] ^= 0xFF
        try bytes.write(to: survivor)
        _ = await cache.stage(requestID: "r-fresh", promptTokens: fresh + [1], cacheScope: "")
        cache.completeStaging(requestID: "r-fresh")
        #expect(cache.stats().corruptDropped == 1)
        #expect(cache.index.count == 7)
        #expect(!FileManager.default.fileExists(atPath: survivor.path))
        #expect(epochStore.current == originalEpoch)
        #expect(try SSDCacheEpochStore(root: dir, binding: binding).current == originalEpoch)
        #expect(cache.prefixCacheV2Capability() == original)
        #expect(cache.takeNextPrefixCacheV2Sequence(expectedEpoch: originalEpoch) == 3)
    }

    @Test("a binding change still wipes the root, rotates, and disowns the superseded cache")
    func bindingChangeStillRotates() async throws {
        let dir = try tempDir("epoch-binding-change")
        defer { try? FileManager.default.removeItem(at: dir) }
        let binding = fixtureBinding()
        let epochStore = try SSDCacheEpochStore(root: dir, binding: binding)
        let originalEpoch = try #require(epochStore.current)
        let clock = ClockBox(10_000)
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: clock,
            epochStore: epochStore)
        defer { cache.close() }
        cache.startBackgroundTasks(sweepIntervalSeconds: 3_600)
        _ = try await waitForCapability(cache)
        donateFixture(cache, tokens: Array(0 ..< tokenCount), seed: 1.0)
        #expect(await waitForIndexCount(cache, atLeast: 8))

        let rebound = SSDCacheEpochStore.Binding(
            modelId: binding.modelId,
            modelAggregateHash: binding.modelAggregateHash,
            promptContractId: "rebound-prompt-contract",
            blockHashVersion: binding.blockHashVersion,
            blockSize: binding.blockSize,
            layoutEpoch: binding.layoutEpoch,
            keyFingerprint: binding.keyFingerprint)
        let successor = try SSDCacheEpochStore(root: dir, binding: rebound)
        let rotated = try #require(successor.current)
        #expect(rotated != originalEpoch)
        #expect(dbk3Files(under: dir).isEmpty)
        // The superseded cache stops advertising and refuses per-file
        // removals, so it can never unlink the successor's files.
        #expect(epochStore.current == nil)
        #expect(cache.prefixCacheV2Capability() == nil)
        #expect(cache.evictOldestEntry() == 0)
        #expect(cache.index.count == 8, "a disowned cache must not mutate the root")
        // Index-only reconciliation still runs, so the disowned cache stops
        // reporting bytes the successor's wipe already removed.
        #expect(cache.diskBytesOnDisk > 0)
        cache.reconcileExternalRemovals()
        #expect(cache.index.count == 0)
        #expect(cache.diskBytesOnDisk == 0)
    }

    private func blockFile(dir: URL, kek: SymmetricKey, tokens: [Int], block: Int) -> URL {
        let chain = CBv2BlockHasher(
            blockSize: fixtureBlockSize, promptContractID: "test-prompt-contract"
        ).chainHashes(tokens: tokens)
        return SSDBlockStore.fileURL(
            root: dir,
            tag16Hex: SSDLookupKeys.hex(
                SSDLookupKeys(kek: kek).tag16(chainHash: chain[block], cacheSalt: "")))
    }

    @Test("a block unlinked behind the index shortens the run as absence, not corruption")
    func unlinkedBlockShortensWithoutCorruption() async throws {
        let dir = try tempDir("absent-mid-run")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let epochStore = try SSDCacheEpochStore(root: dir, binding: fixtureBinding())
        let epoch = try #require(epochStore.current)
        let cache = makeCache(dir: dir, kek: kek, clock: ClockBox(10_000), epochStore: epochStore)
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: tokens)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()

        try FileManager.default.removeItem(
            at: blockFile(dir: dir, kek: kek, tokens: tokens, block: 4))
        #expect(cache.index.count == 8)
        let staged = await cache.stage(
            requestID: "r-short", promptTokens: tokens + [1], cacheScope: "")
        #expect(staged.disposition == .staged(
            matchedTokens: 4 * fixtureBlockSize,
            expectedPrefillTokensSaved: 4 * fixtureBlockSize,
            shortenedByCorruption: false))
        cache.completeStaging(requestID: "r-short")
        #expect(cache.stats().corruptDropped == 0)
        #expect(cache.index.count == 7)
        #expect(epochStore.current == epoch)
    }

    @Test("a leading block unlinked behind the index is an absent miss, not corruption")
    func unlinkedLeadingBlockIsAbsentMiss() async throws {
        let dir = try tempDir("absent-leading")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let epochStore = try SSDCacheEpochStore(root: dir, binding: fixtureBinding())
        let epoch = try #require(epochStore.current)
        let cache = makeCache(dir: dir, kek: kek, clock: ClockBox(10_000), epochStore: epochStore)
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)
        donateFixture(cache, tokens: tokens)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()

        try FileManager.default.removeItem(
            at: blockFile(dir: dir, kek: kek, tokens: tokens, block: 0))
        let missed = await cache.stage(
            requestID: "r-absent", promptTokens: tokens + [1], cacheScope: "")
        #expect(missed.disposition == .missAbsent)
        #expect(cache.stats().corruptDropped == 0)
        #expect(cache.index.count == 7)
        #expect(epochStore.current == epoch)
        #expect(dbk3Files(under: dir).count == 7, "no surviving block was deleted")
    }

    @Test("concurrent readers and eviction never report corruption or rotate the epoch")
    func concurrentReadersAndEviction() async throws {
        let dir = try tempDir("reader-vs-eviction")
        defer { try? FileManager.default.removeItem(at: dir) }
        let epochStore = try SSDCacheEpochStore(root: dir, binding: fixtureBinding())
        let epoch = try #require(epochStore.current)
        let clock = ClockBox(10_000)
        let cache = makeCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, epochStore: epochStore)
        defer { cache.close() }
        cache.startBackgroundTasks(sweepIntervalSeconds: 3_600)
        let capability = try await waitForCapability(cache)
        let prompts = [Array(0 ..< tokenCount), Array(9000 ..< (9000 + tokenCount))]

        for round in 0 ..< 6 {
            for (offset, tokens) in prompts.enumerated() {
                donateFixture(cache, tokens: tokens, seed: Float(offset + 1))
                #expect(await waitForIndexCount(cache, atLeast: 8 * (offset + 1)))
                clock.advance(1)
            }
            await cache.waitForWritesForTesting()
            let seen = await withTaskGroup(of: [SSDPrefixCacheStageDisposition].self) { group in
                for reader in 0 ..< 3 {
                    group.addTask {
                        var dispositions: [SSDPrefixCacheStageDisposition] = []
                        for attempt in 0 ..< 4 {
                            let id = "r-\(round)-\(reader)-\(attempt)"
                            let result = await cache.stage(
                                requestID: id,
                                promptTokens: prompts[(reader + attempt) % 2] + [1],
                                cacheScope: "")
                            dispositions.append(result.disposition)
                            cache.completeStaging(requestID: id)
                        }
                        return dispositions
                    }
                }
                group.addTask {
                    var passes = 0
                    while cache.index.count > 0, passes < 1_000 {
                        _ = cache.evictOldestEntry()
                        passes += 1
                        await Task.yield()
                    }
                    return []
                }
                var all: [SSDPrefixCacheStageDisposition] = []
                for await dispositions in group { all += dispositions }
                return all
            }
            #expect(seen.count == 12)
            #expect(!seen.contains(.missCorrupt))
            #expect(cache.index.count == 0)
            #expect(dbk3Files(under: dir).isEmpty)
        }
        #expect(cache.stats().corruptDropped == 0)
        #expect(cache.stats().evictions == 6 * 16)
        #expect(epochStore.current == epoch)
        #expect(cache.prefixCacheV2Capability() == capability)
    }

    @Test("a crash between unlink and index update reconciles from disk on restart without a new epoch")
    func crashMidRemovalReconcilesOnRestart() async throws {
        let dir = try tempDir("crash-mid-removal")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let binding = fixtureBinding()
        let clock = ClockBox(10_000)
        let firstEpochStore = try SSDCacheEpochStore(root: dir, binding: binding)
        let epoch = try #require(firstEpochStore.current)
        let first = makeCache(dir: dir, kek: kek, clock: clock, epochStore: firstEpochStore)
        first.startBackgroundTasks(sweepIntervalSeconds: 3_600)
        _ = try await waitForCapability(first)
        #expect(first.takeNextPrefixCacheV2Sequence(expectedEpoch: epoch) == 1)
        let old = Array(0 ..< tokenCount)
        let fresh = Array(9000 ..< (9000 + tokenCount))
        donateFixture(first, tokens: old, seed: 1.0)
        #expect(await waitForIndexCount(first, atLeast: 8))
        donateFixture(first, tokens: fresh, seed: 2.0)
        #expect(await waitForIndexCount(first, atLeast: 16))
        await first.waitForWritesForTesting()

        // Simulate the crash mid-sweep: the older prefix's files are gone,
        // the RAM index never learned, and the process dies.
        for block in 0 ..< 8 {
            try FileManager.default.removeItem(
                at: blockFile(dir: dir, kek: kek, tokens: old, block: block))
        }
        #expect(first.index.count == 16)
        await first.closeAndWait()

        let restartedEpochStore = try SSDCacheEpochStore(root: dir, binding: binding)
        #expect(restartedEpochStore.current == epoch)
        let restarted = makeCache(dir: dir, kek: kek, clock: clock, epochStore: restartedEpochStore)
        defer { restarted.close() }
        restarted.startBackgroundTasks(sweepIntervalSeconds: 3_600)
        let capability = try await waitForCapability(restarted)
        #expect(capability.cacheEpoch == epoch)
        #expect(restarted.index.count == 8)
        #expect(restarted.index.totalBytes == dbk3Files(under: dir).reduce(0) {
            $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        })
        #expect(restarted.takeNextPrefixCacheV2Sequence(expectedEpoch: epoch) == 2)
        #expect((await restarted.stage(
            requestID: "r-fresh", promptTokens: fresh + [1], cacheScope: "")).staged)
        restarted.completeStaging(requestID: "r-fresh")
        let missed = await restarted.stage(
            requestID: "r-old", promptTokens: old + [1], cacheScope: "")
        #expect(missed.disposition == .missAbsent)
        #expect(restarted.stats().corruptDropped == 0)
    }

    @Test("reconciliation drops a symlink-replaced indexed file without following it")
    func reconciliationDropsSymlinkReplacement() throws {
        let dir = try tempDir("reconcile-symlink")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000))
        defer { cache.close() }

        let tag = Data(repeating: 0xaa, count: 16)
        let url = SSDBlockStore.fileURL(
            root: dir, tag16Hex: SSDLookupKeys.hex(tag))
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outside = dir.deletingLastPathComponent().appendingPathComponent(
            "ssd-reconcile-outside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("outside-must-survive".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: url, withDestinationURL: outside)
        cache.index.insert(tag16: tag, fileBytes: 32, lastAccess: 1)

        cache.reconcileExternalRemovals()

        #expect(cache.index.count == 0)
        #expect(try Data(contentsOf: outside) == Data("outside-must-survive".utf8))
        #expect(SSDBlockStore.indexedBlockFileStatus(at: url, under: dir) == .invalid)
    }

    @Test("budget eviction skips an undeletable oldest file and removes another victim")
    func budgetEvictionContinuesPastUndeletableOldest() throws {
        let dir = try tempDir("lru-undeletable")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = SSDDiskBudget()
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            diskBudget: budget)
        defer { cache.close() }

        let oldTag = Data(repeating: 0xaa, count: 16)
        let newerTag = Data(repeating: 0xbb, count: 16)
        let oldURL = SSDBlockStore.fileURL(
            root: dir, tag16Hex: SSDLookupKeys.hex(oldTag))
        let newerURL = SSDBlockStore.fileURL(
            root: dir, tag16Hex: SSDLookupKeys.hex(newerTag))
        try FileManager.default.createDirectory(
            at: oldURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: newerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: oldURL)
        try Data(repeating: 2, count: 64).write(to: newerURL)
        cache.index.insert(tag16: oldTag, fileBytes: 64, lastAccess: 1)
        cache.index.insert(tag16: newerTag, fileBytes: 64, lastAccess: 2)

        let oldFanout = oldURL.deletingLastPathComponent()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: oldFanout.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: oldFanout.path)
        }

        #expect(budget.enforce(budgetBytes: 64) == 1)
        #expect(cache.stats().evictions == 1)
        #expect(cache.index.count == 1)
        #expect(cache.index.contains(tag16: oldTag))
        #expect(FileManager.default.fileExists(atPath: oldURL.path))
        #expect(!FileManager.default.fileExists(atPath: newerURL.path))
    }

    @Test("TTL telemetry counts only successful owned-file removals")
    func ttlTelemetryExcludesInvalidIndexDrops() throws {
        let dir = try tempDir("ttl-success-count")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            ttlSeconds: 1)
        defer { cache.close() }

        let symlinkTag = Data(repeating: 0xaa, count: 16)
        let regularTag = Data(repeating: 0xbb, count: 16)
        let symlinkURL = SSDBlockStore.fileURL(
            root: dir, tag16Hex: SSDLookupKeys.hex(symlinkTag))
        let regularURL = SSDBlockStore.fileURL(
            root: dir, tag16Hex: SSDLookupKeys.hex(regularTag))
        try FileManager.default.createDirectory(
            at: symlinkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: regularURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outside = dir.deletingLastPathComponent().appendingPathComponent(
            "ssd-ttl-outside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("outside-must-survive".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: symlinkURL, withDestinationURL: outside)
        try Data(repeating: 3, count: 64).write(to: regularURL)
        cache.index.insert(tag16: symlinkTag, fileBytes: 64, lastAccess: 1)
        cache.index.insert(tag16: regularTag, fileBytes: 64, lastAccess: 1)

        cache.sweepExpiredEntries()

        #expect(cache.index.count == 0)
        #expect(cache.stats().ttlExpired == 1)
        #expect(!FileManager.default.fileExists(atPath: regularURL.path))
        #expect(try Data(contentsOf: outside) == Data("outside-must-survive".utf8))
    }

    @Test("endurance write cap: an exhausted token bucket drops donations, engine unaffected")
    func writeCapDropsDonations() async throws {
        let dir = try tempDir("cap")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        // 1-byte/day cap: the first block write already exceeds it.
        let cache = makeCache(dir: dir, kek: kek, clock: clock, maxWriteBytesPerDay: 1)
        defer { cache.close() }

        donateFixture(cache, tokens: Array(0 ..< tokenCount))
        // Deterministic settling: poll until the donation is accounted as
        // dropped (either pre-extraction or in the write consumer).
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, cache.stats().donationsDropped == 0 {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(cache.stats().donationsDropped >= 1)
        #expect(cache.stats().blocksWritten == 0)
        #expect(dbk3Files(under: dir).isEmpty)
    }

    @Test("exhausted write cap: donation dropped BEFORE extraction (synchronous), tags settled for retry")
    func writeCapSkipsExtractionSynchronously() async throws {
        let dir = try tempDir("cap-sync")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        // 1-byte/day cap: `mightAcceptWrite(perBlockBytes)` is false from
        // the first donation.
        let cache = makeCache(dir: dir, kek: kek, clock: clock, maxWriteBytesPerDay: 1)
        defer { cache.close() }

        donateFixture(cache, tokens: Array(0 ..< tokenCount))
        // The endurance pre-check drops the donation INSIDE donate() —
        // before any device-slice/eval/host-copy and before the write-
        // behind queue — so the drop is visible synchronously, no consumer
        // polling. (Pre-fix, the drop only landed asynchronously at the
        // consumer's per-block tryConsume, after full extraction.)
        #expect(cache.stats().donationsDropped == 8)
        #expect(cache.stats().blocksWritten == 0)
        #expect(dbk3Files(under: dir).isEmpty)

        // The skip settles the in-flight dedupe tags: the SAME prefix can
        // be re-donated later (counted as dropped again) instead of being
        // stranded in `inFlightWrites` until restart.
        donateFixture(cache, tokens: Array(0 ..< tokenCount))
        #expect(cache.stats().donationsDropped == 16)
    }

    @Test("stage pre-floor is overflow-safe: absurd MIN_EFFECTIVE_TOKENS disables staging, never traps")
    func stagePreFloorOverflowSafe() async throws {
        let dir = try tempDir("floor-overflow")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)

        // Seed real on-disk blocks with a sanely-configured writer.
        let writer = makeCache(dir: dir, kek: kek, clock: clock)
        donateFixture(writer, tokens: Array(0 ..< tokenCount))
        #expect(await waitForIndexCount(writer, atLeast: 8))
        writer.close()

        // Same dir, operator-misconfigured benefit floor: the stage
        // pre-floor sum (adoptionBound + minEffective) would trap on naive
        // addition. It must instead saturate and DISABLE staging.
        let cache = makeCache(
            dir: dir, kek: kek, clock: clock,
            adoptionBound: 1, minEffectiveTokens: Int.max)
        defer { cache.close() }
        cache.scanOnDisk()
        #expect(cache.index.count == 8, "scan must index the seeded blocks")
        #expect(
            !(await cache.stage(
                requestID: "r-overflow",
                promptTokens: Array(0 ..< tokenCount) + [99],
                cacheScope: "")).staged)
    }
}

// MARK: - Provider-confirmed durable-ready receipts

@Suite("SSD prefix cache: durable-ready receipts", .serialized)
struct SSDPrefixCacheReadyReceiptTests {
    private func correlatedDonate(
        _ cache: SSDPrefixCache,
        requestID: CBv2RequestID,
        tokenCount: Int,
        seed: Float = 1
    ) {
        cache.donate(
            requestID: requestID,
            tokens: Array(0 ..< tokenCount),
            snapshots: fixtureSnapshots(tokenCount: tokenCount, seed: seed),
            layerKinds: fixtureLayerKinds,
            cacheSalt: "scope")
    }

    @Test("ready is durable/readable and increases across successive donations")
    func monotonicReady() async throws {
        let dir = try tempDir("ready-monotonic")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            minEffectiveTokens: fixtureBlockSize)
        defer { cache.close() }
        let box = ReadyReceiptBox()
        let requestID = CBv2RequestID(41)
        cache.registerReadyReceipt(requestID: requestID, callback: box.append)

        correlatedDonate(cache, requestID: requestID, tokenCount: 64)
        #expect(await box.waitForCount(1))
        #expect(box.snapshot[0].readyTokens == 64)
        #expect(box.snapshot[0].requiredRecomputeTokens == 0)
        #expect(box.snapshot[0].expectedPrefillTokensSaved == 64)
        #expect(try #require(box.snapshot[0].stageMs) > 0)
        #expect(try #require(box.snapshot[0].stageMs) <= PrefixCacheReadyResult.maxStageMs)

        correlatedDonate(cache, requestID: requestID, tokenCount: 72)
        #expect(await box.waitForCount(2))
        #expect(box.snapshot.map(\.readyTokens) == [64, 72])

        // Re-donation of the same terminal prefix is durable but must not
        // emit a duplicate/non-increasing receipt.
        correlatedDonate(cache, requestID: requestID, tokenCount: 72)
        await cache.waitForWritesForTesting()
        #expect(box.snapshot.count == 2)
    }

    @Test("too-short, rate-limited, immediate-eviction, corrupt, and shutdown donations emit no ready")
    func noReadyFailureMatrix() async throws {
        func run(
            _ label: String,
            make: (URL, SymmetricKey, ClockBox) -> SSDPrefixCache,
            mutate: ((URL) -> Void)? = nil,
            closeBeforeDonate: Bool = false
        ) async throws -> [PrefixCacheReadyResult] {
            let dir = try tempDir(label)
            defer { try? FileManager.default.removeItem(at: dir) }
            let kek = SymmetricKey(size: .bits256)
            let cache = make(dir, kek, ClockBox(10_000))
            let box = ReadyReceiptBox()
            let id = CBv2RequestID(51)
            cache.registerReadyReceipt(requestID: id, callback: box.append)
            if closeBeforeDonate { cache.close() }
            correlatedDonate(cache, requestID: id, tokenCount: 64)
            mutate?(dir)
            await cache.waitForWritesForTesting()
            cache.close()
            return box.snapshot
        }

        // Exactly at donation floor: no write job exists.
        let tooShortDir = try tempDir("ready-short")
        defer { try? FileManager.default.removeItem(at: tooShortDir) }
        let tooShort = makeCache(
            dir: tooShortDir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            minEffectiveTokens: 64)
        let tooShortBox = ReadyReceiptBox()
        tooShort.registerReadyReceipt(requestID: CBv2RequestID(50), callback: tooShortBox.append)
        correlatedDonate(tooShort, requestID: CBv2RequestID(50), tokenCount: 64)
        await tooShort.waitForWritesForTesting()
        #expect(tooShortBox.snapshot.isEmpty)
        tooShort.close()

        #expect(try await run("ready-rate", make: { dir, kek, clock in
            makeCache(
                dir: dir, kek: kek, clock: clock,
                minEffectiveTokens: fixtureBlockSize,
                maxWriteBytesPerDay: 1)
        }).isEmpty)
        #expect(try await run("ready-evict", make: { dir, kek, clock in
            makeCache(
                dir: dir, kek: kek, clock: clock,
                minEffectiveTokens: fixtureBlockSize,
                diskBudgetBytes: 0)
        }).isEmpty)
        #expect(try await run("ready-shutdown", make: { dir, kek, clock in
            makeCache(
                dir: dir, kek: kek, clock: clock,
                minEffectiveTokens: fixtureBlockSize)
        }, closeBeforeDonate: true).isEmpty)

        // Corrupt every landed file inside the post-write whole-root barrier;
        // settlement's authenticated reread must suppress the receipt.
        let corruptDir = try tempDir("ready-corrupt")
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        let corrupt = makeCache(
            dir: corruptDir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            minEffectiveTokens: fixtureBlockSize,
            maintainWholeRoot: {
                for file in dbk3Files(under: corruptDir) {
                    guard var bytes = try? Data(contentsOf: file), bytes.count > 16 else { continue }
                    bytes[bytes.count - 8] ^= 0xff
                    try? bytes.write(to: file)
                }
            })
        let corruptBox = ReadyReceiptBox()
        corrupt.registerReadyReceipt(requestID: CBv2RequestID(52), callback: corruptBox.append)
        correlatedDonate(corrupt, requestID: CBv2RequestID(52), tokenCount: 64)
        await corrupt.waitForWritesForTesting()
        #expect(corruptBox.snapshot.isEmpty)
        corrupt.close()
    }

    @Test("write-behind maintenance/ready never blocks donation return")
    func responsePathNotDelayed() async throws {
        let dir = try tempDir("ready-nonblocking")
        defer { try? FileManager.default.removeItem(at: dir) }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            minEffectiveTokens: fixtureBlockSize,
            maintainWholeRoot: {
                entered.signal()
                release.wait()
            })
        defer { release.signal(); cache.close() }
        let id = CBv2RequestID(61)
        cache.registerReadyReceipt(requestID: id, callback: { _ in })
        let donation = Task {
            correlatedDonate(cache, requestID: id, tokenCount: 64)
            returned.signal()
        }
        let enteredResult = await waitForSemaphore(entered, timeout: .now() + 5)
        #expect(enteredResult == .success)
        // Maintenance stays blocked until after this assertion. An inline
        // donation cannot pass by waiting for the maintenance hook to time out.
        #expect(await waitForSemaphore(returned, timeout: .now() + 5) == .success)
        release.signal()
        await donation.value
        await cache.waitForWritesForTesting()
    }
}

@Suite("SSD prefix cache: ready write failure barriers", .serialized)
struct SSDReadyWriteBarrierTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
        func waitForCount(_ expected: Int, timeout: Duration = .seconds(5)) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if count >= expected { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return count >= expected
        }
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheDonationOutcome] = []

        func set(_ outcome: PrefixCacheDonationOutcome) {
            lock.withLock { values.append(outcome) }
        }

        var outcome: PrefixCacheDonationOutcome? {
            lock.withLock { values.last }
        }

        var count: Int {
            lock.withLock { values.count }
        }
    }

    private enum InjectedWriteError: Error { case failed }

    private func block(_ byte: UInt8) -> SSDBlockWrite {
        let tag = Data(repeating: byte, count: 16)
        return SSDBlockWrite(
            tag16: tag,
            tag16Hex: SSDLookupKeys.hex(tag),
            metadata: SSDBlockMetadata(
                lookupTag: String(repeating: "ab", count: 32),
                weightHash: "w",
                layoutEpoch: "layout",
                blockSize: 8,
                layerCount: 1,
                chunks: [],
                chunkPlaintextSizes: [],
                createdAt: 10_000),
            chunks: [],
            plaintextBytes: 1)
    }

    private func pipeline(
        dir: URL,
        maxJobs: Int = 2,
        volumeSpace: @escaping @Sendable () -> (free: Int, capacity: Int)? = { nil },
        writeBlock: (@Sendable (SSDBlockWrite, URL) throws -> Int)? = nil,
        onBlockSettled: @escaping @Sendable (Data) -> Void = { _ in }
    ) -> SSDWriteBehind {
        SSDWriteBehind(
            config: .init(
                root: dir,
                kekKey: SymmetricKey(size: .bits256),
                strictFsync: false,
                ttlSeconds: 0,
                maxJobs: maxJobs,
                maxQueuedBytes: 1 << 20,
                diskBudgetBytes: { 1 << 20 },
                volumeSpace: volumeSpace,
                nowSeconds: { 10_000 },
                maintainWholeRoot: nil,
                writeBlock: writeBlock),
            rateLimiter: SSDWriteRateLimiter(capBytesPerDay: 0),
            index: SSDBlockIndex(),
            diskBudget: SSDDiskBudget(),
            stats: SSDPrefixCacheStatsBox(),
            onBlockSettled: onBlockSettled,
            sweepExpired: {})
    }

    @Test("a large disk with 95 GB free can donate below five percent free")
    func largeVolumeDonation() async throws {
        let dir = try tempDir("large-volume-donation")
        defer { try? FileManager.default.removeItem(at: dir) }
        let writes = Counter()
        let durable = Counter()
        let outcome = OutcomeBox()
        let writer = pipeline(
            dir: dir,
            volumeSpace: { (free: 94_941_983_360, capacity: 1_995_165_736_960) },
            writeBlock: { _, _ in writes.increment(); return 1 })
        #expect(writer.submit(.init(
            blocks: [block(1)], totalBytes: 1,
            onDurable: { durable.increment(); return true },
            onOutcome: outcome.set)))
        await writer.waitUntilDrained()
        writer.close()
        #expect(writes.count == 1)
        #expect(durable.count == 1)
        #expect(outcome.outcome == .donated)
    }

    @Test("pending donation must fit above the free-space reserve", arguments: [0, 1, 2])
    func pendingDonationReserve(headroom: Int) async throws {
        let dir = try tempDir("pending-donation-reserve-\(headroom)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let writes = Counter()
        let settled = Counter()
        let durable = Counter()
        let outcome = OutcomeBox()
        let writer = pipeline(
            dir: dir,
            volumeSpace: {
                (free: SSDPrefixCachePolicy.lowDiskAbsoluteFloorBytes + headroom,
                 capacity: 2_000_000_000_000)
            },
            writeBlock: { _, _ in writes.increment(); return 1 },
            onBlockSettled: { _ in settled.increment() })
        // Each block fits in one byte; the complete two-byte donation must fit.
        #expect(writer.submit(.init(
            blocks: [block(1), block(2)], totalBytes: 2,
            onDurable: { durable.increment(); return true },
            onOutcome: outcome.set)))
        await writer.waitUntilDrained()
        writer.close()
        let fits = headroom >= 2
        #expect(writes.count == (fits ? 2 : 0))
        #expect(settled.count == 2)
        #expect(durable.count == (fits ? 1 : 0))
        #expect(outcome.outcome == (fits ? .donated : .diskUnavailable))
        #expect(outcome.count == 1)
    }

    @Test("low disk, generic write error, ENOSPC, and shutdown never cross durable barrier")
    func failureMatrix() async throws {
        let dir = try tempDir("ready-write-failures")
        defer { try? FileManager.default.removeItem(at: dir) }

        let lowCounter = Counter()
        let lowSettled = Counter()
        let lowOutcome = OutcomeBox()
        let low = pipeline(
            dir: dir,
            volumeSpace: { (free: 0, capacity: 1) },
            onBlockSettled: { _ in lowSettled.increment() })
        #expect(low.submit(.init(
            blocks: [block(1)], totalBytes: 1,
            onDurable: { lowCounter.increment(); return true },
            onOutcome: lowOutcome.set)))
        #expect(await lowSettled.waitForCount(1))
        low.close()
        await low.waitUntilDrained()
        #expect(lowCounter.count == 0)
        #expect(lowOutcome.outcome == .diskUnavailable)

        let errorCounter = Counter()
        let errorSettled = Counter()
        let errorOutcome = OutcomeBox()
        let generic = pipeline(
            dir: dir,
            writeBlock: { _, _ in throw InjectedWriteError.failed },
            onBlockSettled: { _ in errorSettled.increment() })
        #expect(generic.submit(.init(
            blocks: [block(2)], totalBytes: 1,
            onDurable: { errorCounter.increment(); return true },
            onOutcome: errorOutcome.set)))
        #expect(await errorSettled.waitForCount(1))
        generic.close()
        await generic.waitUntilDrained()
        #expect(errorCounter.count == 0)
        #expect(errorOutcome.outcome == .writeFailed)

        let enospcCounter = Counter()
        let enospcSettled = Counter()
        let enospcOutcome = OutcomeBox()
        let enospc = pipeline(
            dir: dir,
            writeBlock: { _, _ in throw POSIXError(.ENOSPC) },
            onBlockSettled: { _ in enospcSettled.increment() })
        #expect(enospc.submit(.init(
            blocks: [block(3)], totalBytes: 1,
            onDurable: { enospcCounter.increment(); return true },
            onOutcome: enospcOutcome.set)))
        #expect(await enospcSettled.waitForCount(1))
        enospc.close()
        await enospc.waitUntilDrained()
        #expect(enospcCounter.count == 0)
        #expect(enospcOutcome.outcome == .diskUnavailable)

        let closedCounter = Counter()
        let closed = pipeline(dir: dir)
        closed.close()
        #expect(closed.submitWithResult(.init(
            blocks: [block(4)], totalBytes: 1,
            onDurable: { closedCounter.increment(); return true })) == .closed)
        #expect(closedCounter.count == 0)
    }

    @Test("in-flight close classifies correlated and uncorrelated durable writes as cache_closed")
    func inFlightCloseOutcome() async throws {
        for correlated in [false, true] {
            let dir = try tempDir("inflight-close-\(correlated)")
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let settled = Counter()
            let readyAttempted = Counter()
            let outcome = OutcomeBox()
            let writer = pipeline(
                dir: dir,
                writeBlock: { _, _ in
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                    return 1
                },
                onBlockSettled: { _ in settled.increment() })
            let onDurable: (@Sendable () -> Bool)?
            if correlated {
                onDurable = { @Sendable in
                    readyAttempted.increment()
                    return false
                }
            } else {
                onDurable = nil
            }

            #expect(writer.submit(.init(
                blocks: [block(correlated ? 0xA1 : 0xB2)],
                totalBytes: 1,
                onDurable: onDurable,
                onOutcome: outcome.set)))
            #expect(await waitForSemaphore(entered, timeout: .now() + 5) == .success)
            writer.close()
            release.signal()
            await writer.waitUntilDrained()

            #expect(settled.count == 1)
            #expect(readyAttempted.count == (correlated ? 1 : 0))
            #expect(outcome.outcome == .cacheClosed)
            #expect(outcome.count == 1)
            try? FileManager.default.removeItem(at: dir)
        }

        let failedDir = try tempDir("inflight-close-write-failure")
        let failedEntered = DispatchSemaphore(value: 0)
        let failedRelease = DispatchSemaphore(value: 0)
        let failedOutcome = OutcomeBox()
        let failedWriter = pipeline(
            dir: failedDir,
            writeBlock: { _, _ in
                failedEntered.signal()
                _ = failedRelease.wait(timeout: .now() + 5)
                throw InjectedWriteError.failed
            })
        #expect(failedWriter.submit(.init(
            blocks: [block(0xC3)],
            totalBytes: 1,
            onOutcome: failedOutcome.set)))
        #expect(await waitForSemaphore(failedEntered, timeout: .now() + 5) == .success)
        failedWriter.close()
        failedRelease.signal()
        await failedWriter.waitUntilDrained()
        #expect(failedOutcome.outcome == .writeFailed)
        #expect(failedOutcome.count == 1)
        try? FileManager.default.removeItem(at: failedDir)
    }

    @Test("queue overflow drops the new receipt job without blocking")
    func queueDrop() async throws {
        let dir = try tempDir("ready-queue-drop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let settled = Counter()
        let pipeline = pipeline(dir: dir, maxJobs: 1, writeBlock: { block, _ in
            if block.tag16.first == 1 {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            return 1
        }, onBlockSettled: { _ in settled.increment() })
        defer { release.signal(); pipeline.close() }
        #expect(pipeline.submit(.init(blocks: [block(1)], totalBytes: 1)))
        let enteredResult = await waitForSemaphore(entered, timeout: .now() + 5)
        #expect(enteredResult == .success)
        #expect(pipeline.submit(.init(blocks: [block(2)], totalBytes: 1)))
        let dropped = Counter()
        #expect(pipeline.submitWithResult(.init(
            blocks: [block(3)], totalBytes: 1,
            onDurable: { dropped.increment(); return true })) == .queueFull)
        #expect(dropped.count == 0)
        release.signal()
        #expect(await settled.waitForCount(2))
        pipeline.close()
        await pipeline.waitUntilDrained()
    }
}

// MARK: - Staging reservation hygiene

private final class BudgetAvailableBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64

    init(_ value: UInt64) { self.value = value }

    func set(_ value: UInt64) {
        lock.withLock { self.value = value }
    }

    var current: UInt64 {
        lock.withLock { value }
    }
}

private final class SSDDeadlineRejectEngine: CBv2Engine, @unchecked Sendable {
    private let lock = NSLock()
    private var _continuations: [AsyncStream<CBv2Event>.Continuation] = []
    private var _deadlineSubmissions = 0

    var continuations: [AsyncStream<CBv2Event>.Continuation] {
        lock.withLock { _continuations }
    }

    var deadlineSubmissions: Int {
        lock.withLock { _deadlineSubmissions }
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        lock.withLock { _continuations.append(continuation) }
        var usage = CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: 0)
        var timing = CBv2RequestTiming()
        timing.prefillFirstLaunchNanos = 1_000_000
        timing.promptComputedNanos = 1_001_000_000
        usage.timing = timing
        request.onPrefillCompleted?(usage)
        return stream
    }

    func submit(
        _ request: CBv2Request,
        firstTokenDeadline: CBv2FirstTokenDeadlineAdmission
    ) async throws -> CBv2FirstTokenDeadlineResult {
        lock.withLock { _deadlineSubmissions += 1 }
        return .deadlineUnreachable(projectedWork: .unbounded())
    }

    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        .init(
            activeRequests: 0,
            waitingRequests: 0,
            kvBytesInUse: 0,
            kvBytesCapacity: 0,
            activeTokens: 0)
    }
    func shutdown() async {}
}

private struct SSDDeadlineTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "x" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [1, 2, 3] }
}

@Suite("SSD prefix cache: staging reservations", .serialized)
struct SSDPrefixCacheReservationTests {

    private let tokenCount = 64

    private func makeBudget(headroomGiB: UInt64 = 64) -> GlobalKVCacheBudget {
        GlobalKVCacheBudget(
            capFraction: 0.9,
            activationReserveBytes: 0,
            configReserveBytes: 0,
            memorySnapshot: {
                GlobalKVCacheBudget.MemorySnapshot(
                    total: headroomGiB * 1_073_741_824, active: 0, cache: 0,
                    systemAvailable: headroomGiB * 1_073_741_824)
            })
    }

    private func makeStagedCache(
        dir: URL, kek: SymmetricKey, clock: ClockBox, kvBudget: GlobalKVCacheBudget
    ) async -> SSDPrefixCache {
        let cache = makeCache(dir: dir, kek: kek, clock: clock, kvBudget: kvBudget)
        cache.donate(
            tokens: Array(0 ..< tokenCount),
            snapshots: fixtureSnapshots(tokenCount: tokenCount),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)
        _ = await waitForIndexCount(cache, atLeast: 8)
        return cache
    }

    private func waitForZeroOutstanding(
        _ budget: GlobalKVCacheBudget, timeout: Duration = .seconds(10)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await budget.outstandingReservedBytes() == 0 { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await budget.outstandingReservedBytes() == 0
    }

    @Test("success path: reserve before read, release at endAdoption")
    func successPathReleases() async throws {
        let dir = try tempDir("res-ok")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        let cache = await makeStagedCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, kvBudget: budget)
        defer { cache.close() }

        let prompt = Array(0 ..< tokenCount) + [1]
        #expect((await cache.stage(requestID: "req-ok", promptTokens: prompt, cacheScope: "")).staged)
        #expect(await budget.outstandingReservedBytes() > 0)
        let hit = try #require(
            cache.lookup(tokens: prompt, layerKinds: fixtureLayerKinds, cacheSalt: nil))
        cache.endAdoption(tokens: prompt, matched: hit.matched, cacheSalt: nil)
        #expect(await waitForZeroOutstanding(budget), "endAdoption must release the reservation")
        #expect(cache.bytesInUse == 0)
    }

    @Test("corrupt tail block: reservation + accounting shrink to the SHORTENED run")
    func shortenedRunShrinksReservation() async throws {
        let dir = try tempDir("res-shortened")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        let kek = SymmetricKey(size: .bits256)
        let cache = await makeStagedCache(
            dir: dir, kek: kek, clock: clock, kvBudget: budget)
        defer { cache.close() }

        // Identify the LAST chain block's file via the production name
        // derivation (chain hash -> HMAC tag under K_lookup) and corrupt it,
        // so stage() reads 7 good blocks and then hits the auth failure.
        let tokens = Array(0 ..< tokenCount)
        let hasher = CBv2BlockHasher(
            blockSize: fixtureBlockSize, promptContractID: "test-prompt-contract")
        let chain = hasher.chainHashes(tokens: tokens)
        let keys = SSDLookupKeys(kek: kek)
        let fileURL: (Int) -> URL = { i in
            SSDBlockStore.fileURL(
                root: dir,
                tag16Hex: SSDLookupKeys.hex(
                    keys.tag16(chainHash: chain[i], cacheSalt: "")))
        }
        let lastURL = fileURL(chain.count - 1)
        var bytes = try Data(contentsOf: lastURL)
        bytes[bytes.count - 10] ^= 0xFF
        try bytes.write(to: lastURL)

        let prompt = tokens + [7]
        let stageResult = await cache.stage(
            requestID: "req-short", promptTokens: prompt, cacheScope: "")
        #expect(stageResult.staged)
        #expect(stageResult.disposition == .staged(
            matchedTokens: 7 * fixtureBlockSize,
            expectedPrefillTokensSaved: 7 * fixtureBlockSize,
            shortenedByCorruption: true))
        let expectedBytes = stageResult.deviceBytes
        #expect(expectedBytes > 0)
        #expect(cache.stats().corruptDropped == 1)
        // Regression (Codex, v0.7.5 SSD review): the reservation and the
        // staging accounting must reflect exact rehydrated MLX bytes for the
        // SHORTENED run — never the original run or encrypted file overhead.
        #expect(await budget.outstandingReservedBytes() == UInt64(expectedBytes))
        #expect(cache.bytesInUse == expectedBytes)

        // The shortened run adopts and the balanced release drains fully.
        let hit = try #require(
            cache.lookup(tokens: prompt, layerKinds: fixtureLayerKinds, cacheSalt: nil))
        #expect(hit.matched == (chain.count - 1) * fixtureBlockSize)
        cache.endAdoption(tokens: prompt, matched: hit.matched, cacheSalt: nil)
        #expect(await waitForZeroOutstanding(budget), "endAdoption must release the reservation")
        #expect(cache.bytesInUse == 0)
    }

    @Test("backstop path (lookup never ran): completeStaging releases")
    func backstopReleases() async throws {
        let dir = try tempDir("res-backstop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        let cache = await makeStagedCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, kvBudget: budget)
        defer { cache.close() }

        let prompt = Array(0 ..< tokenCount) + [1]
        #expect((await cache.stage(requestID: "req-b", promptTokens: prompt, cacheScope: "")).staged)
        #expect(await budget.outstandingReservedBytes() > 0)
        cache.completeStaging(requestID: "req-b")
        #expect(await waitForZeroOutstanding(budget))
        #expect(cache.bytesInUse == 0)
        // Idempotent.
        cache.completeStaging(requestID: "req-b")
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("bridge deadline refusal abandons a real staged SSD hit")
    func bridgeDeadlineRefusalReleasesRealStaging() async throws {
        let dir = try tempDir("res-bridge-deadline")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let cache = await makeStagedCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            kvBudget: budget)
        defer { cache.close() }
        let engine = SSDDeadlineRejectEngine()
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: "test-model",
            tokenizer: TokenizerHandle(SSDDeadlineTokenizer()),
            eosTokenIds: [],
            prefillDeadlineMode: .enforce,
            kvBudget: budget,
            ssdPrefixCache: cache)
        let request = ChatCompletionRequest(
            model: "test-model",
            messages: [ChatMessage(role: "user", content: "hi")],
            max_tokens: 1)

        // Calibrate the isolated service rate without touching the SSD tier.
        let baseline = await bridge.submitTokenized(
            promptTokens: Array(repeating: 999, count: tokenCount),
            request: request,
            requestId: "ssd-rate-baseline",
            cacheEnabled: false)
        let baselineConsumer = Task { for await _ in baseline {} }
        await bridge.backdateSubmissionForTesting(
            requestId: "ssd-rate-baseline",
            byMilliseconds: 1_000)
        let baselineContinuation = try #require(engine.continuations.first)
        baselineContinuation.yield(.delta(text: "x", tokens: [11], logprobs: nil))
        baselineContinuation.yield(.finished(
            reason: .stop,
            usage: CBv2Usage(
                promptTokens: tokenCount,
                completionTokens: 1,
                prefixCacheOutcome: .disabled)))
        baselineContinuation.finish()
        _ = await baselineConsumer.value
        #expect(await bridge._testIsolatedPrefillTps() > 0)

        let stagesBefore = cache.stats().stages
        await #expect(throws: PreContentDeadlineFailure.deadlineUnreachable) {
            _ = try await bridge.submitTokenized(
                promptTokens: Array(0 ..< tokenCount) + [1],
                request: request,
                requestId: "ssd-deadline-refusal",
                firstContentDeadline: FirstContentDeadline(
                    relativeBudgetMilliseconds: 60_000))
        }

        #expect(engine.deadlineSubmissions == 1)
        #expect(cache.stats().stages == stagesBefore + 1)
        #expect(await waitForZeroOutstanding(budget))
        #expect(cache.bytesInUse == 0)
        #expect(await bridge._testPendingSubmissionCount() == 0)
        #expect(await bridge._testPendingEngineIDCount() == 0)
        #expect(await bridge._testLivePumpCount() == 0)
    }

    @Test("cancel path: a cancelled staging task releases and stages nothing")
    func cancelReleases() async throws {
        let dir = try tempDir("res-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        let cache = await makeStagedCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, kvBudget: budget)
        defer { cache.close() }

        let prompt = Array(0 ..< tokenCount) + [1]
        let task = Task { () -> Bool in
            // Guarantee the cancellation flag is observed before staging
            // starts its read loop.
            while !Task.isCancelled { await Task.yield() }
            return (await cache.stage(requestID: "req-x", promptTokens: prompt, cacheScope: "")).staged
        }
        task.cancel()
        let staged = await task.value
        #expect(!staged)
        #expect(await waitForZeroOutstanding(budget))
        #expect(cache.bytesInUse == 0)
    }

    @Test("refusal path: no shared-budget headroom ⇒ no staging, no leak")
    func refusalUnderPressure() async throws {
        let dir = try tempDir("res-refuse")
        defer { try? FileManager.default.removeItem(at: dir) }
        // A budget whose headroom is ~zero: total tiny, everything reserved.
        let budget = GlobalKVCacheBudget(
            capFraction: 0.9,
            activationReserveBytes: 0,
            configReserveBytes: 0,
            memorySnapshot: {
                GlobalKVCacheBudget.MemorySnapshot(
                    total: 1, active: 0, cache: 0, systemAvailable: 1)
            })
        let clock = ClockBox(10_000)
        let cache = await makeStagedCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, kvBudget: budget)
        defer { cache.close() }

        let prompt = Array(0 ..< tokenCount) + [1]
        let staged = await cache.stage(requestID: "req-p", promptTokens: prompt, cacheScope: "")
        #expect(!staged.staged, "refusal under memory pressure must be a silent recompute")
        #expect(staged.disposition == .skippedCapacity)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(cache.bytesInUse == 0)
    }

    @Test("streaming peak reserves native destinations and bounded crypto buffers")
    func streamingPeakReservationCoversDestinationsAndScratch() async throws {
        let dir = try tempDir("res-conversion-peak")
        defer { try? FileManager.default.removeItem(at: dir) }
        let available = BudgetAvailableBox(64 * 1_073_741_824)
        let budget = GlobalKVCacheBudget(
            capFraction: 0.9,
            activationReserveBytes: 0,
            configReserveBytes: 0,
            memorySnapshot: {
                GlobalKVCacheBudget.MemorySnapshot(
                    total: 64 * 1_073_741_824,
                    active: 0,
                    cache: 0,
                    systemAvailable: available.current)
            })
        let cache = await makeStagedCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            kvBudget: budget)
        defer { cache.close() }
        let fileBytes = try dbk3Files(under: dir).reduce(0) { total, url in
            total + (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        #expect(fileBytes > 0)
        let peak = try #require(SSDNativePrefixBuilder.stagingPeakBytes(runBytes: fileBytes))
        available.set(UInt64(peak - 1))

        let refused = await cache.stage(
            requestID: "req-peak",
            promptTokens: Array(0 ..< tokenCount) + [1],
            cacheScope: "")
        #expect(refused.disposition == .skippedCapacity)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(cache.bytesInUse == 0)

        available.set(UInt64(peak))
        let staged = await cache.stage(
            requestID: "req-peak-success",
            promptTokens: Array(0 ..< tokenCount) + [1],
            cacheScope: "")
        #expect(staged.staged)
        #expect(staged.deviceBytes > 0)
        #expect(await budget.outstandingReservedBytes() == UInt64(staged.deviceBytes))
        cache.completeStaging(requestID: "req-peak-success")
        #expect(await waitForZeroOutstanding(budget))
        #expect(cache.bytesInUse == 0)
    }

    @Test("close(): open tickets drained, reservations released, files kept")
    func closeDrainsTickets() async throws {
        let dir = try tempDir("res-close")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        let cache = await makeStagedCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, kvBudget: budget)

        let prompt = Array(0 ..< tokenCount) + [1]
        #expect((await cache.stage(requestID: "req-c", promptTokens: prompt, cacheScope: "")).staged)
        #expect(await budget.outstandingReservedBytes() > 0)
        cache.close()
        #expect(await waitForZeroOutstanding(budget))
        #expect(cache.bytesInUse == 0)
        // On-disk files SURVIVE close — durable warmth is the feature.
        #expect(!dbk3Files(under: dir).isEmpty)
    }

    @Test("concurrent same-prefix requests bind exact tickets to one reserved entry")
    func sharedEntryReservedExactlyOnce() async throws {
        // Regression (Codex, v0.7.5 SSD review — SSDPrefixCache staging
        // ticket accounting): when two concurrent same-prefix requests
        // attach to a single staged entry, the shared KV budget must be
        // charged for that entry's bytes EXACTLY ONCE, and the reservation
        // must persist for the whole residency window. Pre-fix, each
        // attached request took its own per-request reservation (double
        // charge), and `endAdoption` popped an ARBITRARY staging ticket —
        // so one request's adoption could release a still-pinned peer's
        // reservation, leaving the resident staged MLX arrays with NO
        // GlobalKVCacheBudget reservation (an over-admission hole under the
        // memory cap).
        let dir = try tempDir("res-shared")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        let cache = await makeStagedCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock, kvBudget: budget)
        defer { cache.close() }

        let prompt = Array(0 ..< tokenCount) + [1]
        let requestA = CBv2RequestID(101)
        let requestB = CBv2RequestID(102)
        // Race both stages. One creates the entry and the other attaches,
        // regardless of which disk read wins.
        async let stageA = cache.stage(
            requestID: requestA, promptTokens: prompt, cacheScope: "")
        async let stageB = cache.stage(
            requestID: requestB, promptTokens: prompt, cacheScope: "")
        let (resultA, resultB) = await (stageA, stageB)
        #expect(resultA.staged)
        #expect(resultB.staged)
        let sharedReservation = await budget.outstandingReservedBytes()
        #expect(sharedReservation > 0)
        // Charged ONCE: attaching adds a residency ticket, not a reservation.
        // (Pre-fix this was 2 × afterA.)
        #expect(
            sharedReservation == UInt64(cache.bytesInUse),
            "attaching to a staged entry must not add a second reservation")
        #expect(cache.bytesInUse == Int(sharedReservation))

        // An unrelated request cannot consume either staged ticket. B can
        // finish while A's lookup is still delayed without stealing A's pin.
        #expect(cache.lookup(
            requestID: CBv2RequestID(999),
            tokens: prompt,
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil) == nil)
        let hitB = try #require(cache.lookup(
            requestID: requestB,
            tokens: prompt,
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil))
        cache.endAdoption(
            requestID: requestB,
            tokens: prompt,
            matched: hitB.matched,
            cacheSalt: nil)
        cache.completeStaging(requestID: requestB)
        #expect(
            await budget.outstandingReservedBytes() == sharedReservation,
            "a resident shared entry must stay reserved until its LAST user leaves")
        #expect(cache.bytesInUse == Int(sharedReservation))

        // A's slower lookup remains valid after B's terminal backstop. Only
        // A can balance A's ticket; then the shared reservation drains.
        let hitA = try #require(cache.lookup(
            requestID: requestA,
            tokens: prompt,
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil))
        cache.endAdoption(
            requestID: requestA,
            tokens: prompt,
            matched: hitA.matched,
            cacheSalt: nil)
        cache.completeStaging(requestID: requestA)
        #expect(await waitForZeroOutstanding(budget), "the last user must drain the entry reservation")
        #expect(cache.bytesInUse == 0)
    }

    @Test("same-prefix attachment needs no spare provisional headroom")
    func attachAtCapacity() async throws {
        let dir = try tempDir("res-attach-full")
        defer { try? FileManager.default.removeItem(at: dir) }
        let available = BudgetAvailableBox(64 * 1_073_741_824)
        let budget = GlobalKVCacheBudget(
            capFraction: 0.9,
            activationReserveBytes: 0,
            configReserveBytes: 0,
            memorySnapshot: {
                GlobalKVCacheBudget.MemorySnapshot(
                    total: 64 * 1_073_741_824,
                    active: 0,
                    cache: 0,
                    systemAvailable: available.current)
            })
        let cache = await makeStagedCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            kvBudget: budget)
        defer { cache.close() }
        let prompt = Array(0 ..< tokenCount) + [1]
        let first = await cache.stage(
            requestID: "attach-a",
            promptTokens: prompt,
            cacheScope: "")
        #expect(first.staged)
        let reserved = await budget.outstandingReservedBytes()
        #expect(reserved == UInt64(first.deviceBytes))
        available.set(reserved)

        let second = await cache.stage(
            requestID: "attach-b",
            promptTokens: prompt,
            cacheScope: "")
        #expect(second.staged)
        #expect(second.deviceBytes == first.deviceBytes)
        #expect(await budget.outstandingReservedBytes() == reserved)

        cache.completeStaging(requestID: "attach-a")
        cache.completeStaging(requestID: "attach-b")
        #expect(await waitForZeroOutstanding(budget))
    }

    @Test("two cache instances may reserve the same raw receipt id independently")
    func instanceNamespacesPreventGlobalReservationCollisions() async throws {
        let parent = try tempDir("res-instance-namespace")
        defer { try? FileManager.default.removeItem(at: parent) }
        let budget = makeBudget()
        let clock = ClockBox(10_000)
        try FileManager.default.createDirectory(
            at: parent.appendingPathComponent("aaaaaaaaaaaa"),
            withIntermediateDirectories: false)
        try FileManager.default.createDirectory(
            at: parent.appendingPathComponent("bbbbbbbbbbbb"),
            withIntermediateDirectories: false)
        let cacheA = await makeStagedCache(
            dir: parent.appendingPathComponent("aaaaaaaaaaaa"),
            kek: SymmetricKey(size: .bits256),
            clock: clock,
            kvBudget: budget)
        let cacheB = await makeStagedCache(
            dir: parent.appendingPathComponent("bbbbbbbbbbbb"),
            kek: SymmetricKey(size: .bits256),
            clock: clock,
            kvBudget: budget)
        defer { cacheA.close(); cacheB.close() }

        let requestID = CBv2RequestID(1)
        let prompt = Array(0 ..< tokenCount) + [1]
        let resultA = await cacheA.stage(
            requestID: requestID, promptTokens: prompt, cacheScope: "")
        let resultB = await cacheB.stage(
            requestID: requestID, promptTokens: prompt, cacheScope: "")

        #expect(resultA.staged)
        #expect(resultB.staged)
        #expect(await budget.outstandingReservedBytes()
            == UInt64(cacheA.bytesInUse + cacheB.bytesInUse))
        #expect((await budget.reservationIDsForTesting()).count == 2)

        await cacheA.abandonStaging(requestID: requestID)
        await cacheB.abandonStaging(requestID: requestID)
        #expect(await budget.outstandingReservedBytes() == 0)
    }
}

// MARK: - Own-root isolation (kv3 is a sibling of the retired kv root)

@Suite("SSD prefix cache: own root outside the retired kv tree")
struct SSDRootIsolationTests {

    @Test("cacheDirectory lives under darkbloom/kv3, never under the legacy darkbloom/kv root")
    func rootIsOutsideLegacyTree() {
        let dir = SSDPrefixCacheFactory.cacheDirectory(modelId: "gpt-oss-20b")
        let path = dir.path
        #expect(path.contains("/darkbloom/kv3/"),
            "SSD tier must use its own root: \(path)")
        // The critical invariant: NOT inside the retired pre-v0.7.5 root
        // (kv3 is a SIBLING of kv, not a subtree).
        #expect(!path.contains("/darkbloom/kv/"),
            "SSD tier must never live under the legacy kv root: \(path)")
        // Stable modelKey derivation (12-hex prefix of SHA256(modelId)).
        #expect(dir.lastPathComponent.count == 12)
    }
}

@Suite("SSD prefix cache: unloaded whole-root maintenance", .serialized)
struct SSDWholeRootMaintenanceTests {
    private func writeOwnedFile(
        root: URL,
        modelKey: String,
        tagHex: String,
        modifiedAt: Int64,
        payloadBytes: Int = 128
    ) throws -> URL {
        let modelRoot = root.appendingPathComponent(modelKey, isDirectory: true)
        try SSDBlockStore.prepareModelRoot(
            dedicatedRoot: root,
            modelRoot: modelRoot)
        let url = SSDBlockStore.fileURL(root: modelRoot, tag16Hex: tagHex)
        let chunk = Data(repeating: 7, count: payloadBytes)
        let metadata = SSDBlockMetadata(
            lookupTag: String(repeating: "ab", count: 32),
            weightHash: "weight",
            layoutEpoch: "layout",
            blockSize: 8,
            layerCount: 1,
            chunks: [.init(
                layerIndex: 0,
                tensor: 0,
                shape: [1, 1, 1, 1],
                dtype: "float16")],
            chunkPlaintextSizes: [chunk.count],
            createdAt: modifiedAt)
        try SSDBlockStore.write(
            to: url,
            metadata: metadata,
            chunks: [chunk],
            kekKey: SymmetricKey(size: .bits256))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(modifiedAt))],
            ofItemAtPath: url.path)
        return url
    }

    private func writeOwnedTemp(
        root: URL,
        modelKey: String,
        tagHex: String,
        uuid: UUID,
        modifiedAt: Int64,
        payloadBytes: Int
    ) throws -> URL {
        let destination = SSDBlockStore.fileURL(
            root: root.appendingPathComponent(modelKey, isDirectory: true),
            tag16Hex: tagHex)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = SSDBlockStore.temporaryFileURL(for: destination, uuid: uuid)
        try Data(repeating: 9, count: payloadBytes).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(modifiedAt))],
            ofItemAtPath: url.path)
        return url
    }

    @Test("startup sweep expires files in unloaded model directories")
    func unloadedTTL() throws {
        let root = try tempDir("whole-root-ttl")
        defer { try? FileManager.default.removeItem(at: root) }
        let expired = try writeOwnedFile(
            root: root,
            modelKey: "aaaaaaaaaaaa",
            tagHex: "aa00112233445566778899aabbccddee",
            modifiedAt: 1_000)
        let fresh = try writeOwnedFile(
            root: root,
            modelKey: "bbbbbbbbbbbb",
            tagHex: "bb00112233445566778899aabbccddee",
            modifiedAt: 1_950)

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 900,
            nowSeconds: 2_000,
            budgetBytes: Int.max)
        #expect(result.ttlExpired == 1)
        #expect(!FileManager.default.fileExists(atPath: expired.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test("disk budget is global across unloaded model directories")
    func globalBudget() throws {
        let root = try tempDir("whole-root-budget")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try writeOwnedFile(
            root: root,
            modelKey: "111111111111",
            tagHex: "1100112233445566778899aabbccddee",
            modifiedAt: 1_000,
            payloadBytes: 256)
        let fresh = try writeOwnedFile(
            root: root,
            modelKey: "222222222222",
            tagHex: "2200112233445566778899aabbccddee",
            modifiedAt: 2_000,
            payloadBytes: 256)
        let freshBytes = try fresh.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 10_000,
            nowSeconds: 2_100,
            budgetBytes: freshBytes)
        #expect(result.budgetEvicted == 1)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(result.bytesAfter <= freshBytes)
    }

    @Test("whole-root eviction of an unloaded model keeps its epoch and sequence")
    func unloadedEvictionKeepsEpoch() throws {
        let root = try tempDir("whole-root-epoch")
        defer { try? FileManager.default.removeItem(at: root) }
        let modelKey = "333333333333"
        let modelRoot = root.appendingPathComponent(modelKey, isDirectory: true)
        let block = try writeOwnedFile(
            root: root,
            modelKey: modelKey,
            tagHex: "3300112233445566778899aabbccddee",
            modifiedAt: 1_000,
            payloadBytes: 256)
        let binding = SSDCacheEpochStore.Binding(
            modelId: "model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            blockHashVersion: CBv2BlockHasher.version,
            blockSize: 256,
            layoutEpoch: "layout",
            keyFingerprint: String(repeating: "c", count: 64))
        // The epoch record exists but no store is registered for the root:
        // this is the unloaded-model path of the maintainer.
        let active = try SSDCacheEpochStore(root: modelRoot, binding: binding)
        let original = try #require(active.current)
        #expect(active.takeNextSequence(expectedEpoch: original) == 1)

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 10_000,
            nowSeconds: 2_000,
            budgetBytes: 0)
        #expect(result.budgetEvicted == 1)
        #expect(!FileManager.default.fileExists(atPath: block.path))
        // No capability was advertised for an unloaded model, so the
        // coordinator holds nothing a rotation could invalidate; the record
        // and its sequence counter are left alone for the next load.
        #expect(active.current == original)
        let reopened = try SSDCacheEpochStore(root: modelRoot, binding: binding)
        #expect(reopened.current == original)
        #expect(reopened.takeNextSequence(expectedEpoch: original) == 2)
    }

    @Test("whole-root eviction of an unloaded root without an epoch record still removes orphans")
    func unloadedEvictionWithoutRecord() throws {
        let root = try tempDir("whole-root-no-record")
        defer { try? FileManager.default.removeItem(at: root) }
        let block = try writeOwnedFile(
            root: root,
            modelKey: "555555555555",
            tagHex: "5500112233445566778899aabbccddee",
            modifiedAt: 1_000,
            payloadBytes: 256)
        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 10_000, nowSeconds: 2_000, budgetBytes: 0)
        #expect(result.budgetEvicted == 1)
        #expect(!FileManager.default.fileExists(atPath: block.path))
    }

    @Test("whole-root eviction keeps an active cache advertising the same epoch")
    func activeWholeRootEvictionKeepsCapabilityReady() async throws {
        let root = try tempDir("whole-root-active-epoch")
        defer { try? FileManager.default.removeItem(at: root) }
        let modelRoot = root.appendingPathComponent("444444444444", isDirectory: true)
        try FileManager.default.createDirectory(
            at: modelRoot, withIntermediateDirectories: true)
        let binding = SSDCacheEpochStore.Binding(
            modelId: "test-model",
            modelAggregateHash: "test-weight-hash",
            promptContractId: "test-prompt-contract",
            blockHashVersion: CBv2BlockHasher.version,
            blockSize: fixtureBlockSize,
            layoutEpoch: SSDBlockStore.layoutEpoch(
                blockSize: fixtureBlockSize, layerKinds: fixtureLayerKinds),
            keyFingerprint: String(repeating: "d", count: 64))
        let epochStore = try SSDCacheEpochStore(root: modelRoot, binding: binding)
        let cache = makeCache(
            dir: modelRoot,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            diskBudget: .shared,
            epochStore: epochStore)
        defer { cache.close() }
        cache.startBackgroundTasks(sweepIntervalSeconds: 3_600)

        var advertised: PrefixCacheV2Capability?
        for _ in 0 ..< 100 {
            advertised = cache.prefixCacheV2Capability()
            if advertised != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let original = try #require(advertised)
        let tokens = Array(0 ..< 64)
        cache.donate(
            tokens: tokens,
            snapshots: fixtureSnapshots(tokenCount: tokens.count),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 1))
        await cache.waitForWritesForTesting()

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 10_000,
            nowSeconds: 10_000,
            budgetBytes: 0)
        #expect(result.budgetEvicted > 0)
        // The active store reconciled its index inside the removal barrier;
        // no separate reconcile pass is needed and the epoch is unchanged.
        #expect(cache.index.count == 0)
        let after = try #require(cache.prefixCacheV2Capability())
        #expect(after.cacheEpoch == original.cacheEpoch)
        SSDDiskBudget.shared.reconcileAll()
        #expect(cache.prefixCacheV2Capability()?.cacheEpoch == original.cacheEpoch)
        #expect(cache.takeNextPrefixCacheV2Sequence(expectedEpoch: original.cacheEpoch) == 1)
    }

    @Test("a disowned, unclosed cache cannot stop whole-root TTL expiry under its root")
    func disownedCacheDoesNotBlockExpiry() async throws {
        let root = try tempDir("whole-root-disowned")
        defer { try? FileManager.default.removeItem(at: root) }
        let modelKey = "666666666666"
        let modelRoot = root.appendingPathComponent(modelKey, isDirectory: true)
        try FileManager.default.createDirectory(
            at: modelRoot, withIntermediateDirectories: true)
        func binding(_ fingerprint: String) -> SSDCacheEpochStore.Binding {
            SSDCacheEpochStore.Binding(
                modelId: "test-model",
                modelAggregateHash: "test-weight-hash",
                promptContractId: "test-prompt-contract",
                blockHashVersion: CBv2BlockHasher.version,
                blockSize: fixtureBlockSize,
                layoutEpoch: SSDBlockStore.layoutEpoch(
                    blockSize: fixtureBlockSize, layerKinds: fixtureLayerKinds),
                keyFingerprint: fingerprint)
        }
        // The maintainer finds active stores through the shared budget.
        let cache = makeCache(
            dir: modelRoot,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            diskBudget: .shared,
            epochStore: try SSDCacheEpochStore(
                root: modelRoot, binding: binding(String(repeating: "d", count: 64))))
        defer { cache.close() }
        #expect(cache.ownsEvictionRoot)

        let successor = try SSDCacheEpochStore(
            root: modelRoot, binding: binding(String(repeating: "f", count: 64)))
        let epoch = try #require(successor.current)
        #expect(!cache.ownsEvictionRoot)

        let expired = try writeOwnedFile(
            root: root,
            modelKey: modelKey,
            tagHex: "6600112233445566778899aabbccddee",
            modifiedAt: 1_000)
        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 900,
            nowSeconds: 2_000,
            budgetBytes: Int.max)
        #expect(result.ttlExpired == 1)
        #expect(!FileManager.default.fileExists(atPath: expired.path))
        // Expiry is a per-file removal: the successor's epoch is untouched.
        #expect(successor.current == epoch)
    }

    @Test("young temp bytes consume global budget without making the active temp evictable")
    func youngTempBudgetAccounting() throws {
        let root = try tempDir("whole-root-temp-budget")
        defer { try? FileManager.default.removeItem(at: root) }
        let completed = try writeOwnedFile(
            root: root,
            modelKey: "111111111111",
            tagHex: "1100112233445566778899aabbccddee",
            modifiedAt: 1_000,
            payloadBytes: 256)
        let now: Int64 = 10_000
        let temp = try writeOwnedTemp(
            root: root,
            modelKey: "222222222222",
            tagHex: "2200112233445566778899aabbccddee",
            uuid: #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")),
            modifiedAt: now - SSDBlockStore.crashTempTTLSeconds + 1,
            payloadBytes: 257)
        let tempBytes = try #require(
            temp.resourceValues(forKeys: [.fileSizeKey]).fileSize)

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 0,
            nowSeconds: now,
            budgetBytes: tempBytes)
        #expect(result.budgetEvicted == 1)
        #expect(!FileManager.default.fileExists(atPath: completed.path))
        #expect(FileManager.default.fileExists(atPath: temp.path))
        #expect(result.bytesAfter == tempBytes)

        let belowTempBudget = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 0,
            nowSeconds: now,
            budgetBytes: tempBytes - 1)
        #expect(belowTempBudget.budgetEvicted == 0)
        #expect(belowTempBudget.bytesAfter == tempBytes)
        #expect(FileManager.default.fileExists(atPath: temp.path))
    }

    @Test("malformed exact-looking files remain untouched without DBK3 ownership proof")
    func malformedLookalikePreserved() throws {
        let root = try tempDir("whole-root-lookalike")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("abcdefabcdef", isDirectory: true)
        let fanout = model.appendingPathComponent("ab", isDirectory: true)
        try FileManager.default.createDirectory(at: fanout, withIntermediateDirectories: true)
        let lookalike = fanout.appendingPathComponent(
            "ab00112233445566778899aabbccddee.dbk3")
        try Data("not-a-darkbloom-block".utf8).write(to: lookalike)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)],
            ofItemAtPath: lookalike.path)

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 1,
            nowSeconds: 10_000,
            budgetBytes: 0)
        #expect(result.filesSeen == 0)
        #expect(FileManager.default.fileExists(atPath: lookalike.path))
    }

    @Test("a header corrupted after an earlier pass loses its ownership proof, even with its mtime restored")
    func remembersHeaderVerdictsOnlyForUnchangedFiles() throws {
        let root = try tempDir("whole-root-verdict-change")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeOwnedFile(
            root: root,
            modelKey: "abcdefabcdef",
            tagHex: "ab00112233445566778899aabbccddee",
            modifiedAt: 1_000)
        #expect(SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 1_000_000, nowSeconds: 2_000, budgetBytes: Int.max).filesSeen == 1)
        #expect(SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 1_000_000, nowSeconds: 2_000, budgetBytes: Int.max).filesSeen == 1)

        // Same size and mtime; only the status-change time records the write.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(repeating: 0, count: 64))
        try handle.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file.path)

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 1, nowSeconds: 10_000, budgetBytes: 0)
        #expect(result.filesSeen == 0)
        #expect(result.ttlExpired == 0 && result.budgetEvicted == 0)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("a malformed lookalike replaced by a block is owned on the next pass")
    func replacedLookalikeIsReadAgain() throws {
        let root = try tempDir("whole-root-verdict-replace")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = root.appendingPathComponent("abcdefabcdef", isDirectory: true)
        let fanout = model.appendingPathComponent("ab", isDirectory: true)
        try FileManager.default.createDirectory(at: fanout, withIntermediateDirectories: true)
        let lookalike = fanout.appendingPathComponent("ab00112233445566778899aabbccddee.dbk3")
        try Data("not-a-darkbloom-block".utf8).write(to: lookalike)
        #expect(SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 1_000_000, nowSeconds: 2_000, budgetBytes: Int.max).filesSeen == 0)

        let block = try writeOwnedFile(
            root: root,
            modelKey: "abcdefabcdef",
            tagHex: "ab00112233445566778899aabbccddee",
            modifiedAt: 1_000)
        #expect(block.path == lookalike.path)
        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 900, nowSeconds: 10_000, budgetBytes: Int.max)
        #expect(result.filesSeen == 1)
        #expect(result.ttlExpired == 1)
        #expect(!FileManager.default.fileExists(atPath: block.path))
    }

    @Test("a header read that failed outside the unchanged file is retried by the next pass")
    func failedHeaderReadIsRetried() throws {
        let container = try tempDir("whole-root-verdict-retry")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: container.path)
            try? FileManager.default.removeItem(at: container)
        }
        let root = container.appendingPathComponent("kv3", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = try writeOwnedFile(
            root: root,
            modelKey: "abcdefabcdef",
            tagHex: "ab00112233445566778899aabbccddee",
            modifiedAt: 1_000)

        // Search-only access keeps the walk working but fails the header
        // read's descriptor chain (EACCES here; EIO or EMFILE in production).
        // Neither the file nor its identity changes.
        func blockedPass() throws -> SSDWholeRootMaintainer.Result {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o100], ofItemAtPath: container.path)
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o700], ofItemAtPath: container.path)
            }
            return SSDWholeRootMaintainer.shared.maintain(
                root: root, ttlSeconds: 900, nowSeconds: 10_000, budgetBytes: Int.max)
        }
        let blocked = try blockedPass()
        #expect(blocked.filesSeen == 0 && blocked.ttlExpired == 0)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // A file remembered as readable is not reused while its directory
        // chain fails the read checks.
        #expect(SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 1_000_000, nowSeconds: 2_000, budgetBytes: Int.max).filesSeen == 1)
        let blockedAfterRead = try blockedPass()
        #expect(blockedAfterRead.filesSeen == 0 && blockedAfterRead.ttlExpired == 0)
        #expect(FileManager.default.fileExists(atPath: file.path))

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root, ttlSeconds: 900, nowSeconds: 10_000, budgetBytes: Int.max)
        #expect(result.filesSeen == 1)
        #expect(result.ttlExpired == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("maintenance rejects roots reached through a symlinked ancestor")
    func symlinkedRootIsNeverTraversed() throws {
        let container = try tempDir("whole-root-symlink-container")
        let root = container.appendingPathComponent("kv3", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stale = try writeOwnedTemp(
            root: root,
            modelKey: "abcdefabcdef",
            tagHex: "ab00112233445566778899aabbccddee",
            uuid: try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")),
            modifiedAt: 1_000,
            payloadBytes: 64)
        let alias = container.deletingLastPathComponent().appendingPathComponent(
            "ssd-prefix-root-alias-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: alias, withDestinationURL: container)
        defer {
            try? FileManager.default.removeItem(at: alias)
            try? FileManager.default.removeItem(at: container)
        }
        let aliasedRoot = alias.appendingPathComponent("kv3", isDirectory: true)

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: aliasedRoot,
            ttlSeconds: 1,
            nowSeconds: 10_000,
            budgetBytes: 0)
        #expect(result == SSDWholeRootMaintainer.Result())
        #expect(SSDBlockStore.sweepStaleTempFiles(
            under: aliasedRoot.appendingPathComponent("abcdefabcdef", isDirectory: true),
            nowSeconds: 10_000) == 0)
        #expect(FileManager.default.fileExists(atPath: stale.path))
    }

    @Test("whole-root sweep preserves young and near-match temps but removes stale owned temps")
    func tempCleanupUsesAgeAndExactOwnership() throws {
        let root = try tempDir("whole-root-temp-ownership")
        defer { try? FileManager.default.removeItem(at: root) }
        let now: Int64 = 10_000
        let uuid = "01234567-89AB-CDEF-0123-456789ABCDEF"
        let tag = "ab00112233445566778899aabbccddee"
        let exactName = "\(tag).dbk3.darkbloom-tmp.\(uuid)"

        func create(
            _ relativeDirectory: String,
            _ name: String,
            modifiedAt: Int64 = 0
        ) throws -> URL {
            let directory = root.appendingPathComponent(relativeDirectory, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(name)
            try Data("incomplete".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(modifiedAt))],
                ofItemAtPath: url.path)
            return url
        }

        let stale = try create(
            "abcdefabcdef/ab", exactName,
            modifiedAt: now - SSDBlockStore.crashTempTTLSeconds)
        let young = try create(
            "abcdefabcdef/ab",
            "\(tag).dbk3.darkbloom-tmp.31234567-89AB-CDEF-0123-456789ABCDEF",
            modifiedAt: now - SSDBlockStore.crashTempTTLSeconds + 1)
        let preserved = try [
            young,
            // UUID values differ so case-only near-matches remain distinct on
            // the default case-insensitive macOS filesystem.
            create("abcdefabcdef/ab", "\(tag).dbk3.darkbloom-tmp.11234567-89ab-cdef-0123-456789abcdef"),
            create("abcdefabcdef/ab", "\(tag).dbk3.darkbloom-tmp.21234567-89AB-cDEF-0123-456789ABCDef"),
            create("abcdefabcdef/ab", "AB00112233445566778899aabbccddee.dbk3.darkbloom-tmp.11234567-89AB-CDEF-0123-456789ABCDEF"),
            create("abcdefabcdef/ab", "\(tag).dbk3.darkbloom-tmp.not-a-uuid"),
            create("abcdefabcdef/ab", "\(tag).dbk3.darkbloom-tmp-\(uuid)"),
            create("abcdefabcdef/ab", "\(tag).dbk3.darkbloom-tmp.\(uuid).extra"),
            create("abcdefabcdef/cd", exactName),
            create("not-a-model/ab", exactName),
            create("abcdefabcdef/not-fanout", exactName),
        ]

        let result = SSDWholeRootMaintainer.shared.maintain(
            root: root,
            ttlSeconds: 0,
            nowSeconds: now,
            budgetBytes: 0)
        #expect(result.tempFilesRemoved == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        for url in preserved {
            #expect(FileManager.default.fileExists(atPath: url.path), "preserved \(url.path)")
        }
    }

    @Test("periodic maintenance sweeps stale unloaded-model temps and can restart")
    func periodicRestartSeam() async throws {
        let root = try tempDir("whole-root-periodic")
        defer {
            SSDWholeRootMaintainer.shared.stopPeriodicMaintenance(root: root)
            try? FileManager.default.removeItem(at: root)
        }
        let destination = SSDBlockStore.fileURL(
            root: root.appendingPathComponent("abcdefabcdef", isDirectory: true),
            tag16Hex: "ab00112233445566778899aabbccddee")
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = SSDBlockStore.temporaryFileURL(
            for: destination,
            uuid: try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")))
        try Data("incomplete".utf8).write(to: temp)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970:
                TimeInterval(10_000 - SSDBlockStore.crashTempTTLSeconds))],
            ofItemAtPath: temp.path)

        SSDWholeRootMaintainer.shared.startPeriodicMaintenance(
            root: root,
            ttlSeconds: 900,
            intervalSeconds: 3600,
            nowSeconds: { 10_000 },
            budgetBytes: { 1 << 20 })
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline,
            FileManager.default.fileExists(atPath: temp.path)
        {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(!FileManager.default.fileExists(atPath: temp.path))
        SSDWholeRootMaintainer.shared.stopPeriodicMaintenance(root: root)

        let restartedTemp = SSDBlockStore.temporaryFileURL(
            for: destination,
            uuid: try #require(UUID(uuidString: "11234567-89AB-CDEF-0123-456789ABCDEF")))
        try Data("second-incomplete".utf8).write(to: restartedTemp)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970:
                TimeInterval(10_000 - SSDBlockStore.crashTempTTLSeconds))],
            ofItemAtPath: restartedTemp.path)
        SSDWholeRootMaintainer.shared.startPeriodicMaintenance(
            root: root,
            ttlSeconds: 900,
            intervalSeconds: 3600,
            nowSeconds: { 10_000 },
            budgetBytes: { 1 << 20 })
        let restartDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < restartDeadline,
            FileManager.default.fileExists(atPath: restartedTemp.path)
        {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(!FileManager.default.fileExists(atPath: restartedTemp.path))
    }
}

// MARK: - Per-donation gate (replaces the SSD tier's per-model funding rule)

@Suite("SSD prefix cache: per-donation gate", .serialized)
struct SSDPrefixCacheDonationGateTests {

    /// Wait for accepted writes to settle before asserting nothing was written.
    private func expectNoWrites(_ cache: SSDPrefixCache, dir: URL) async {
        await cache.waitForWritesForTesting()
        #expect(cache.stats().blocksWritten == 0)
        #expect(cache.index.count == 0)
        #expect(dbk3Files(under: dir).isEmpty)
    }

    private func donate(_ cache: SSDPrefixCache, tokenCount: Int) {
        cache.donate(
            tokens: Array(0 ..< tokenCount),
            snapshots: fixtureSnapshots(tokenCount: tokenCount),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)
    }

    @Test("gpt-oss constants: sub-2.5k donations skipped, above-floor donations persist")
    func gptOssConstantsGate() async throws {
        let dir = try tempDir("gate-gptoss")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        // Real gpt-oss-20b numbers: bound 12 × 128 = 1,536; benefit floor
        // 1,024 ⇒ persist only donations of MORE than 2,560 tokens.
        let cache = makeCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock,
            blockSize: 256, adoptionBound: 1536, minEffectiveTokens: 1024)
        defer { cache.close() }

        // Exactly at the floor (2,560 = 10 whole blocks): not adoptable ⇒
        // skipped (disk-wear win; nothing on disk).
        donate(cache, tokenCount: 2560)
        await expectNoWrites(cache, dir: dir)

        // One block past the floor: persists ALL its whole blocks (the
        // leading blocks are needed for the contiguous adoption run).
        donate(cache, tokenCount: 2816 + 3)  // 11 whole blocks + tail
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, cache.index.count < 11 {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(cache.index.count == 11)
        #expect(dbk3Files(under: dir).count == 11)
    }

    @Test("gemma constants: the >27.1k evidence-backed tail caches; shorter writes nothing")
    func gemmaConstantsGate() async throws {
        let dir = try tempDir("gate-gemma")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        // Real Gemma numbers: bound 25,600 + measured saved-token floor 1,536.
        let cache = makeCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock,
            blockSize: 256, adoptionBound: 25_600, minEffectiveTokens: 1_536)
        defer { cache.close() }

        // A typical prompt (4k) AND the exact floor both write nothing —
        // the negative that used to be enforced by excluding gemma wholesale.
        donate(cache, tokenCount: 4096)
        await expectNoWrites(cache, dir: dir)
        donate(cache, tokenCount: 27_136)
        await expectNoWrites(cache, dir: dir)

        // The long-context tail (107 whole blocks = 27,392 tokens) persists.
        donate(cache, tokenCount: 27_392 + 5)
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline, cache.index.count < 107 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(cache.index.count == 107)
    }

    @Test("unknown/saturated adoption bound: never persists (the only 'never cached' case)")
    func saturatedBoundNeverPersists() async throws {
        let dir = try tempDir("gate-unknown")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        let cache = makeCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock,
            blockSize: 256, adoptionBound: Int.max, minEffectiveTokens: 1024)
        defer { cache.close() }
        donate(cache, tokenCount: 26_880)
        await expectNoWrites(cache, dir: dir)
    }

    @Test("persisted-run byte cap: blocks beyond maxStageBytes are never written (leading run kept)")
    func byteCapTrimsPersistedRun() async throws {
        let dir = try tempDir("gate-bytecap")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        // Fixture block bytes: 2 tensors × [1,2,8,8] f16 = 2 × 256 B = 512 B
        // PLAINTEXT (the donate-side cap's unit). Cap at 3 blocks' worth:
        // an 8-block donation persists only blocks 1..3 (a valid contiguous
        // prefix run); 4.. are unstageable wear.
        let kek = SymmetricKey(size: .bits256)
        let writer = makeCache(
            dir: dir, kek: kek, clock: clock,
            minEffectiveTokens: fixtureBlockSize, maxStageBytes: 3 * 512)
        writer.donate(
            tokens: Array(0 ..< 64),
            snapshots: fixtureSnapshots(tokenCount: 64),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)
        #expect(await waitForIndexCount(writer, atLeast: 3))
        await writer.waitForWritesForTesting()
        #expect(writer.index.count == 3)
        #expect(dbk3Files(under: dir).count == 3)
        writer.close()

        // The persisted run is the LEADING prefix (contiguous from block 1):
        // a reader with an uncapped STAGE budget (the stage cap counts
        // on-disk bytes, which include DBK3 overhead) adopts exactly the
        // 3 persisted blocks.
        let reader = makeCache(
            dir: dir, kek: kek, clock: clock, minEffectiveTokens: fixtureBlockSize)
        defer { reader.close() }
        reader.scanOnDisk()
        let staged = await reader.stage(
            requestID: "r-cap", promptTokens: Array(0 ..< 64) + [1], cacheScope: "")
        #expect(staged.staged)
        let hit = reader.lookup(
            tokens: Array(0 ..< 64) + [1], layerKinds: fixtureLayerKinds, cacheSalt: nil)
        #expect(hit?.matched == 3 * fixtureBlockSize)
        if let hit {
            reader.endAdoption(
                tokens: Array(0 ..< 64) + [1], matched: hit.matched, cacheSalt: nil)
        }
        reader.completeStaging(requestID: "r-cap")
    }

    @Test("stage cap below hybrid benefit floor writes no unusable blocks")
    func byteCapBelowBenefitFloorSkipsDonation() async throws {
        let dir = try tempDir("gate-bytecap-floor")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            adoptionBound: 32,
            minEffectiveTokens: 8,
            maxStageBytes: 3 * 512)
        defer { cache.close() }

        donate(cache, tokenCount: 64)
        await expectNoWrites(cache, dir: dir)
    }

    /// The production write-behind bounds: the policy job count and the
    /// queued-byte cap `SSDPrefixCache` derives from the default stage cap.
    private static let productionQueuedByteCap = max(
        SSDPrefixCachePolicy.writeQueueMaxBytes,
        SSDPrefixCachePolicy.defaultMaxStageBytes + SSDPrefixCachePolicy.writeQueueSlackBytes)

    private static func productionWriteBehind(
        dir: URL, stats: SSDPrefixCacheStatsBox = SSDPrefixCacheStatsBox(),
        writeBlock: (@Sendable (SSDBlockWrite, URL) throws -> Int)? = nil
    ) -> SSDWriteBehind {
        SSDWriteBehind(
            config: SSDWriteBehind.Config(
                root: dir, kekKey: SymmetricKey(size: .bits256), strictFsync: false, ttlSeconds: 0,
                maxJobs: SSDPrefixCachePolicy.writeQueueMaxJobs,
                maxQueuedBytes: productionQueuedByteCap,
                diskBudgetBytes: { 1 << 40 },
                volumeSpace: { nil },
                nowSeconds: { 10_000 },
                maintainWholeRoot: nil,
                writeBlock: writeBlock),
            rateLimiter: SSDWriteRateLimiter(capBytesPerDay: 0),
            index: SSDBlockIndex(), diskBudget: SSDDiskBudget(), stats: stats,
            onBlockSettled: { _ in }, sweepExpired: {})
    }

    /// A one-block job CLAIMING `claimedBytes` (tiny real chunks — admission
    /// is what's under test).
    private static func syntheticJob(tagByte: UInt8, claimedBytes: Int) -> SSDDonationJob {
        let tag16 = Data(repeating: tagByte, count: 16)
        let chunk = Data(repeating: 1, count: 256)
        let metadata = SSDBlockMetadata(
            lookupTag: SSDLookupKeys.hex(tag16 + tag16),
            weightHash: "w", layoutEpoch: "e", blockSize: 8, layerCount: 2,
            chunks: [
                SSDBlockChunkDescriptor(
                    layerIndex: 0, tensor: 0, shape: [1, 2, 8, 8], dtype: "float16")
            ],
            chunkPlaintextSizes: [256], createdAt: 10_000)
        return SSDDonationJob(
            blocks: [SSDBlockWrite(
                tag16: tag16, tag16Hex: SSDLookupKeys.hex(tag16),
                metadata: metadata, chunks: [chunk], plaintextBytes: 256)],
            totalBytes: claimedBytes)
    }

    @Test("write-behind admits one full max-size (~600 MB) donation; oversize is dropped, never stalled")
    func writeBehindBigDonationAdmission() async throws {
        let dir = try tempDir("gate-bigjob")
        defer { try? FileManager.default.removeItem(at: dir) }
        // Effective queue-byte cap must clear a ~600 MB gemma tail donation.
        let effectiveCap = Self.productionQueuedByteCap
        #expect(effectiveCap > 629_145_600)

        let stats = SSDPrefixCacheStatsBox()
        let writeBehind = Self.productionWriteBehind(dir: dir, stats: stats)
        defer { writeBehind.close() }

        // A job claiming 600 MB is admitted and consumed: graceful, no stall.
        #expect(writeBehind.submit(Self.syntheticJob(tagByte: 0xA1, claimedBytes: 629_145_600)))
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, stats.snapshot().blocksWritten < 1 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(stats.snapshot().blocksWritten == 1, "600 MB donation must be consumed, not stalled")

        // A job larger than the whole cap is rejected IMMEDIATELY
        // (deterministic regardless of consumer state) — drop, not stall.
        #expect(!writeBehind.submit(Self.syntheticJob(tagByte: 0xB2, claimedBytes: effectiveCap + 1)))
    }

    @Test("behind a blocked writer, six jobs queue only while their bytes fit the queued-byte cap")
    func writeBehindQueueBounds() async throws {
        let dir = try tempDir("gate-queue-bounds")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cap = Self.productionQueuedByteCap
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writeBehind = Self.productionWriteBehind(dir: dir, writeBlock: { block, _ in
            if block.tag16.first == 0 {
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
            }
            return 1
        })
        defer { release.signal(); writeBehind.close() }
        func submit(_ tagByte: UInt8, claimedBytes: Int) -> SSDDonationSubmitResult {
            writeBehind.submitWithResult(Self.syntheticJob(tagByte: tagByte, claimedBytes: claimedBytes))
        }

        // The job being written leaves the queue, so it counts against neither cap.
        #expect(submit(0, claimedBytes: cap) == .accepted)
        #expect(await waitForSemaphore(entered, timeout: .now() + 10) == .success)
        for tagByte: UInt8 in 1 ... 5 {
            #expect(submit(tagByte, claimedBytes: 1) == .accepted)
        }
        // A sixth job slot is free, but the queued-byte cap is not.
        #expect(submit(6, claimedBytes: cap - 4) == .queueFull)
        #expect(submit(6, claimedBytes: cap - 5) == .accepted)
        // Six queued jobs fill the job bound, even for a job with no bytes.
        #expect(submit(7, claimedBytes: 0) == .queueFull)
        release.signal()
        await writeBehind.waitUntilDrained()
    }
}

private final class DonationOutcomeRecorder: PrefixCacheDonationRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [PrefixCacheDonationOutcome: Int] = [:]

    func record(_ outcome: PrefixCacheDonationOutcome) {
        lock.withLock { counts[outcome, default: 0] += 1 }
    }

    func count(_ outcome: PrefixCacheDonationOutcome) -> Int {
        lock.withLock { counts[outcome, default: 0] }
    }
}

@Suite("SSD prefix cache: donation outcomes", .serialized)
struct SSDPrefixCacheDonationOutcomeTests {
    @Test("every donation opportunity settles one bounded outcome")
    func branchOutcomes() async throws {
        let root = try tempDir("donation-outcomes")
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = DonationOutcomeRecorder()

        let noBlock = makeCache(
            dir: root.appendingPathComponent("no-block"),
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            donationRecorder: recorder)
        noBlock.donate(
            tokens: Array(0 ..< 7),
            snapshots: fixtureSnapshots(tokenCount: 7),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)

        let belowFloor = makeCache(
            dir: root.appendingPathComponent("floor"),
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            adoptionBound: 8,
            minEffectiveTokens: 8,
            donationRecorder: recorder)
        belowFloor.donate(
            tokens: Array(0 ..< 16),
            snapshots: fixtureSnapshots(tokenCount: 16),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)

        let incomplete = makeCache(
            dir: root.appendingPathComponent("incomplete"),
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            donationRecorder: recorder)
        incomplete.donate(
            tokens: Array(0 ..< 16),
            snapshots: [nil, nil],
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)

        let stageCapped = makeCache(
            dir: root.appendingPathComponent("stage-cap"),
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            maxStageBytes: 512,
            donationRecorder: recorder)
        stageCapped.donate(
            tokens: Array(0 ..< 16),
            snapshots: fixtureSnapshots(tokenCount: 16),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)

        let rateLimited = makeCache(
            dir: root.appendingPathComponent("rate"),
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            maxWriteBytesPerDay: 1,
            donationRecorder: recorder)
        rateLimited.donate(
            tokens: Array(0 ..< 16),
            snapshots: fixtureSnapshots(tokenCount: 16),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)

        let closed = makeCache(
            dir: root.appendingPathComponent("closed"),
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            donationRecorder: recorder)
        closed.close()
        closed.donate(
            tokens: Array(0 ..< 16),
            snapshots: fixtureSnapshots(tokenCount: 16),
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)

        #expect(recorder.count(.noCompleteBlock) == 1)
        #expect(recorder.count(.belowEffectiveTokenFloor) == 1)
        #expect(recorder.count(.incompleteLayerState) == 1)
        #expect(recorder.count(.stageSizeExceeded) == 1)
        #expect(recorder.count(.writeRateLimited) == 1)
        #expect(recorder.count(.cacheClosed) == 1)

        for cache in [noBlock, belowFloor, incomplete, stageCapped, rateLimited] {
            cache.close()
        }
    }

    @Test("durable and deduplicated donations settle distinctly")
    func durableOutcomes() async throws {
        let dir = try tempDir("donation-durable")
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = DonationOutcomeRecorder()
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            donationRecorder: recorder)
        defer { cache.close() }

        let tokens = Array(0 ..< 16)
        let snapshots = fixtureSnapshots(tokenCount: tokens.count)
        cache.donate(
            tokens: tokens,
            snapshots: snapshots,
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)
        await cache.waitForWritesForTesting()
        #expect(recorder.count(.donated) == 1)

        cache.donate(
            tokens: tokens,
            snapshots: snapshots,
            layerKinds: fixtureLayerKinds,
            cacheSalt: nil)
        #expect(recorder.count(.alreadyDurable) == 1)
        let total = PrefixCacheDonationOutcome.allCases.reduce(0) {
            $0 + recorder.count($1)
        }
        #expect(total == 2)
    }

    @Test("six donations queue behind a blocked writer and the seventh settles write_queue_full")
    func writeQueueFullOutcome() async throws {
        let dir = try tempDir("donation-queue-full")
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = DonationOutcomeRecorder()
        let barrier = SSDCheckpointCoordinationTestSupport.Barrier()
        defer { barrier.release() }
        // Whole-root maintenance runs on the serial writer after a job's
        // blocks land, so blocking it holds that job in flight.
        let cache = makeCache(
            dir: dir,
            kek: SymmetricKey(size: .bits256),
            clock: ClockBox(10_000),
            maintainWholeRoot: { try? barrier.block() },
            donationRecorder: recorder)
        defer { cache.close() }
        let snapshots = fixtureSnapshots(tokenCount: 16)
        func donate(conversation: Int) {
            cache.donate(
                tokens: (0 ..< 16).map { 100 * conversation + $0 },
                snapshots: snapshots,
                layerKinds: fixtureLayerKinds,
                cacheSalt: nil)
        }

        donate(conversation: 0)
        try await SSDCheckpointCoordinationTestSupport.waitUntil { barrier.isEntered }
        for conversation in 1 ... 6 { donate(conversation: conversation) }
        #expect(recorder.count(.writeQueueFull) == 0)
        donate(conversation: 7)
        #expect(recorder.count(.writeQueueFull) == 1)

        barrier.release()
        await cache.waitForWritesForTesting()
        #expect(recorder.count(.donated) == 7)
        #expect(cache.index.count == 14)
        // The refused conversation's blocks were released, so it can retry.
        donate(conversation: 7)
        await cache.waitForWritesForTesting()
        #expect(recorder.count(.donated) == 8)
        #expect(cache.index.count == 16)
    }
}

// MARK: - WS-4.2 windowed sidecar

/// Layout with a window that TILES: blockSize 8, window 16 ⇒ two sidecars per
/// window. Layer 0 is the full-attention (block-cached) layer, layers 1 and 2
/// are storage-owning sliding layers, layer 3 borrows layer 1's KV and must
/// therefore never be persisted.
private let sidecarBlockSize = 8
private let sidecarWindow = 16
private let sidecarLayerKinds: [CBv2LayerKind] = [
    CBv2LayerKind(attention: .full, headDim: fixtureHeadDim, kvHeads: fixtureKVHeads, queryHeads: 4),
    CBv2LayerKind(
        attention: .slidingWindow(sidecarWindow), headDim: fixtureHeadDim,
        kvHeads: fixtureKVHeads, queryHeads: 4),
    CBv2LayerKind(
        attention: .slidingWindow(sidecarWindow), headDim: fixtureHeadDim,
        kvHeads: fixtureKVHeads, queryHeads: 4),
    CBv2LayerKind(
        attention: .slidingWindow(sidecarWindow), sharesKVWithLayer: 1,
        headDim: fixtureHeadDim, kvHeads: fixtureKVHeads, queryHeads: 4),
]

private func sidecarGeometry() -> SSDWindowSidecarGeometry {
    SSDWindowSidecarGeometry.derive(
        layerKinds: sidecarLayerKinds, blockSize: sidecarBlockSize)!
}

private func makeSidecarCache(
    dir: URL,
    kek: SymmetricKey,
    clock: ClockBox,
    geometry: SSDWindowSidecarGeometry? = sidecarGeometry(),
    adoptionBound: Int = 0,
    maxStageBytes: Int = 1 << 30,
    maxWriteBytesPerDay: Int = 0
) -> SSDPrefixCache {
    let config = SSDPrefixCache.Config(
        modelId: "sidecar-model",
        promptContractID: "sidecar-prompt-contract",
        weightHash: "sidecar-weight-hash",
        blockSize: sidecarBlockSize,
        adoptionBoundTokens: adoptionBound,
        layoutEpoch: SSDBlockStore.layoutEpoch(
            blockSize: sidecarBlockSize, layerKinds: sidecarLayerKinds),
        root: dir,
        ttlSeconds: 900,
        minEffectiveTokens: sidecarBlockSize,
        maxStageBytes: maxStageBytes,
        maxStageMillis: 1_000_000,
        windowSidecar: geometry,
        nowSeconds: { clock.now })
    return SSDPrefixCache(
        config: config, kekKey: kek, kvBudget: nil, diskBudget: SSDDiskBudget(),
        maxWriteBytesPerDay: maxWriteBytesPerDay, strictFsync: false,
        diskBudgetBytes: { 1 << 40 })
}

/// Full-layer snapshots (layer 0 only) covering `tokenCount` tokens.
private func sidecarSnapshots(tokenCount: Int)
    -> [(keys: MLXArray, values: MLXArray, offset: Int)?]
{
    _ = LiveInferenceFixtures.ensureMetallibColocated()
    let shape = [1, fixtureKVHeads, tokenCount, fixtureHeadDim]
    let count = shape.reduce(1, *)
    let base = MLXArray(0 ..< count).reshaped(shape).asType(.float16)
    eval(base)
    return [(keys: base, values: (base + 0.5).asType(.float16), offset: tokenCount), nil, nil, nil]
}

/// Sliding-window payloads anchored at `base`, distinct per layer so a
/// layer-order bug cannot pass by accident.
private func sidecarWindows(base: Int, tokens: Int = sidecarWindow)
    -> [SSDWindowSidecar.Window?]
{
    _ = LiveInferenceFixtures.ensureMetallibColocated()
    let shape = [1, fixtureKVHeads, tokens, fixtureHeadDim]
    let count = shape.reduce(1, *)
    func payload(_ seed: Float) -> SSDWindowSidecar.Window {
        let ramp = MLXArray(0 ..< count).reshaped(shape).asType(.float16)
        let keys = (ramp + seed).asType(.float16)
        let values = (ramp - seed).asType(.float16)
        eval(keys, values)
        return (keys: keys, values: values, base: base)
    }
    return [nil, payload(1), payload(2), nil]
}

/// The SAME payloads in the shape `EngineLoopV2.enqueueDonation` hands to
/// `CBv2SlidingWindowDonating`: `CBv2SequenceKV.snapshot()` triples, whose
/// `offset` is the position of the NEXT token, untruncated, and nil at every
/// layer the engine does not donate (full-attention and KV-shared sliding).
private func engineSlidingSnapshots(base: Int, tokens: Int = sidecarWindow)
    -> [(keys: MLXArray, values: MLXArray, offset: Int)?]
{
    sidecarWindows(base: base, tokens: tokens).map { window in
        window.map { (keys: $0.keys, values: $0.values, offset: $0.base + $0.keys.dim(2)) }
    }
}

/// The PLAINTEXT metadata JSON of a DBK3 file, sliced straight out of the
/// bytes on disk — the region `assembleHeader` writes unencrypted so startup
/// can index without the KEK. Layout: magic(4) ‖ version(2) ‖ flags(2) ‖
/// fileIV(12) ‖ u32le wrappedDEKLen ‖ wrappedDEK ‖ u32le metadataLen ‖ metadata.
private func dbk3PlaintextMetadataJSON(_ bytes: Data) -> Data? {
    func uint32LE(at offset: Int) -> Int? {
        guard offset >= 0, bytes.count >= offset + 4 else { return nil }
        var value = 0
        for i in (0 ..< 4).reversed() { value = value << 8 | Int(bytes[bytes.startIndex + offset + i]) }
        return value
    }
    guard bytes.count > 24, Array(bytes.prefix(4)) == SSDBlockStore.magic,
        let dekLength = uint32LE(at: 20)
    else { return nil }
    let metadataLengthOffset = 24 + dekLength
    guard let metadataLength = uint32LE(at: metadataLengthOffset) else { return nil }
    let start = metadataLengthOffset + 4
    guard metadataLength > 0, bytes.count >= start + metadataLength else { return nil }
    return bytes.subdata(in: (bytes.startIndex + start) ..< (bytes.startIndex + start + metadataLength))
}

private func maxAbs(_ a: MLXArray, _ b: MLXArray) -> Float {
    abs(a.asType(.float32) - b.asType(.float32)).max().item(Float.self)
}

@Suite("SSD prefix cache: windowed sidecar (WS-4.2)")
struct SSDWindowSidecarTests {

    private let tokenCount = 64  // 8 whole blocks at blockSize 8

    // MARK: Geometry

    @Test("geometry derives only for layouts whose window tiles into whole blocks")
    func geometryDerivation() {
        let geometry = try! #require(
            SSDWindowSidecarGeometry.derive(
                layerKinds: sidecarLayerKinds, blockSize: sidecarBlockSize))
        #expect(geometry.windowTokens == 16)
        #expect(geometry.blocksPerWindow == 2)
        #expect(geometry.layerCount == 4)
        // The KV-SHARED sliding layer borrows storage and must not be
        // persisted; only the two owning sliding layers are.
        #expect(geometry.layers.map(\.index) == [1, 2])

        func kinds(sliding: Int, window: Int, full: Int) -> [CBv2LayerKind] {
            (0 ..< sliding).map { _ in
                CBv2LayerKind(
                    attention: .slidingWindow(window), headDim: 256, kvHeads: 8, queryHeads: 16)
            } + (0 ..< full).map { _ in
                CBv2LayerKind(attention: .full, headDim: 512, kvHeads: 2, queryHeads: 16)
            }
        }
        // gemma-4-26B: 25 sliding × 1024 + 5 full, at the production block size.
        #expect(
            SSDWindowSidecarGeometry.derive(
                layerKinds: kinds(sliding: 25, window: 1024, full: 5),
                blockSize: 256)?.blocksPerWindow == 4)
        // gpt-oss-20b's 128-token window is SHORTER than one block, so it can
        // never be tiled — it keeps its 1,536-token replay bound.
        #expect(
            SSDWindowSidecarGeometry.derive(
                layerKinds: kinds(sliding: 12, window: 128, full: 12), blockSize: 256) == nil)
        // A window that is not a whole number of blocks fails closed.
        #expect(
            SSDWindowSidecarGeometry.derive(
                layerKinds: kinds(sliding: 4, window: 300, full: 1), blockSize: 256) == nil)
        // Pure full attention has no window to persist.
        #expect(
            SSDWindowSidecarGeometry.derive(
                layerKinds: kinds(sliding: 0, window: 0, full: 24), blockSize: 256) == nil)
        // Mixed window sizes: one payload cannot serve two windows.
        var mixed = kinds(sliding: 2, window: 1024, full: 1)
        mixed[0].attention = .slidingWindow(512)
        #expect(SSDWindowSidecarGeometry.derive(layerKinds: mixed, blockSize: 256) == nil)
    }

    @Test("coveredBlocks: a mid-block donor covers W/blockSize − 1 blocks, and donors tile")
    func coverageArithmetic() {
        let geometry = sidecarGeometry()  // window 16 = 2 blocks of 8
        // Block-aligned donor at offset 64 retains [48, 64) ⇒ blocks 6 and 7.
        #expect(geometry.coveredBlocks(base: 48, tokens: 16, blockCount: 8) == 6 ..< 8)
        // The general case: a donor that stopped mid-block at offset 61 retains
        // [45, 61) and covers only block 6. This is the physics that makes the
        // sidecar PER-BLOCK rather than per-window.
        #expect(geometry.coveredBlocks(base: 45, tokens: 16, blockCount: 8) == 6 ..< 7)
        // Two donors straddling a boundary tile it: 61 gives block 6, 68 gives
        // block 7, and together they complete the window ending at 64.
        #expect(geometry.coveredBlocks(base: 52, tokens: 16, blockCount: 8) == 7 ..< 8)
        // Never more blocks than a window spans, even from a longer payload.
        #expect(geometry.coveredBlocks(base: 0, tokens: 64, blockCount: 8) == 6 ..< 8)
        // Degenerate inputs produce no coverage rather than a bad slice.
        #expect(geometry.coveredBlocks(base: 0, tokens: 0, blockCount: 8).isEmpty)
        #expect(geometry.coveredBlocks(base: 3, tokens: 4, blockCount: 8).isEmpty)
        #expect(geometry.coveredBlocks(base: 48, tokens: 16, blockCount: 0).isEmpty)
    }

    @Test("sidecar tags come from a separate HMAC domain and never collide with block tags")
    func tagDomainSeparation() {
        let keys = SSDLookupKeys(kek: SymmetricKey(size: .bits256))
        let hash = Data(SHA256.hash(data: Data("prefix".utf8)))
        let block = keys.tag(chainHash: hash, cacheSalt: "")
        let window = keys.windowTag(chainHash: hash, cacheSalt: "")
        #expect(block != window)
        #expect(window.count == 32)
        #expect(keys.windowTag16(chainHash: hash, cacheSalt: "").count == 16)
        #expect(keys.windowTag16(chainHash: hash, cacheSalt: "") == window.prefix(16))
        // Scope isolation holds in the sidecar domain too.
        #expect(keys.windowTag(chainHash: hash, cacheSalt: "a") != window)
    }

    @Test("an ordinary block's canonical metadata JSON is unchanged by the new fields")
    func metadataBackwardCompatibility() throws {
        // The AAD is the canonical JSON, so a nil window field that serialized
        // would break every pre-existing file's auth tag on read.
        let metadata = SSDBlockMetadata(
            lookupTag: String(repeating: "ab", count: 32),
            weightHash: "w", layoutEpoch: "e", blockSize: 8, layerCount: 2,
            chunks: [], chunkPlaintextSizes: [], createdAt: 1000)
        let json = try #require(String(
            data: try SSDBlockStore.canonicalEncode(metadata), encoding: .utf8))
        #expect(!json.contains("windowKind"))
        #expect(!json.contains("windowBase"))
        #expect(!json.contains("windowTokens"))
        // …and a sidecar's carries the discriminator and a keyed COMMITMENT
        // to its position — never the position itself.
        let keys = SSDLookupKeys(kek: SymmetricKey(size: .bits256))
        let windowTag = keys.windowTag(
            chainHash: Data(SHA256.hash(data: Data("prefix".utf8))), cacheSalt: "")
        let sidecar = SSDBlockMetadata(
            lookupTag: String(repeating: "ab", count: 32),
            weightHash: "w", layoutEpoch: "e", blockSize: 8, layerCount: 2,
            chunks: [], chunkPlaintextSizes: [], createdAt: 1000,
            windowKind: SSDWindowSidecar.kind,
            windowBaseTag: keys.windowBaseCommitmentHex(windowTag: windowTag, base: 48),
            windowTokens: 8)
        let sidecarJSON = try #require(String(
            data: try SSDBlockStore.canonicalEncode(sidecar), encoding: .utf8))
        #expect(sidecarJSON.contains("\"windowKind\":\"sliding-window-v1\""))
        #expect(
            !sidecarJSON.contains("\"windowBase\":"),
            "the raw absolute-position key must not exist in the AAD JSON")
        #expect(
            sidecarJSON.contains(
                "\"windowBaseTag\":\"\(keys.windowBaseCommitmentHex(windowTag: windowTag, base: 48))\""))
        // The commitment is position-binding: a different base, same file.
        #expect(
            keys.windowBaseCommitmentHex(windowTag: windowTag, base: 48)
                != keys.windowBaseCommitmentHex(windowTag: windowTag, base: 56))
        // …and install-binding: another box's K_lookup commits differently.
        let otherKeys = SSDLookupKeys(kek: SymmetricKey(size: .bits256))
        #expect(
            otherKeys.windowBaseCommitmentHex(windowTag: windowTag, base: 48)
                != keys.windowBaseCommitmentHex(windowTag: windowTag, base: 48))
    }

    // MARK: Lifecycle

    @Test("stage → restart → rehydrate: a windowed sidecar survives and restores byte-exactly")
    func sidecarRestartRoundTrip() async throws {
        let dir = try tempDir("sidecar-warmth")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)
        let windowBase = tokenCount - sidecarWindow  // 48
        let windows = sidecarWindows(base: windowBase)

        let writer = makeSidecarCache(dir: dir, kek: kek, clock: clock)
        writer.donate(
            requestID: nil,
            tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            windowSnapshots: windows,
            layerKinds: sidecarLayerKinds,
            cacheSalt: nil)
        // 8 blocks + 2 sidecars tiling [48, 64).
        #expect(await waitForIndexCount(writer, atLeast: 10))
        await writer.waitForWritesForTesting()
        #expect(writer.stats().windowSidecarsWritten == 2)
        #expect(dbk3Files(under: dir).count == 10)
        writer.close()

        // "Restart": a fresh instance over the same dir and install key. The
        // directory scan is the whole recovery protocol — sidecars are indexed
        // by the same pass that indexes blocks.
        let reader = makeSidecarCache(dir: dir, kek: kek, clock: clock)
        defer { reader.close() }
        reader.scanOnDisk()
        #expect(reader.index.count == 10)

        let prompt = tokens + [9_001]
        let staged = await reader.stage(
            requestID: "req-window", promptTokens: prompt, cacheScope: "")
        #expect(staged.staged)
        #expect(staged.stagedTokens == tokenCount)
        #expect(reader.stats().windowsRestored == 1)

        let restored = try #require(reader.stagedWindow(requestID: "req-window"))
        #expect(restored.count == 4)
        #expect(restored[0] == nil)  // full-attention layer: blocks, not sidecar
        #expect(restored[3] == nil)  // KV-shared sliding layer: borrows layer 1
        for layer in [1, 2] {
            let entry = try #require(restored[layer])
            #expect(entry.base == windowBase, "restored window must anchor at M − W")
            #expect(entry.keys.shape == [1, fixtureKVHeads, sidecarWindow, fixtureHeadDim])
            let donor = try #require(windows[layer])
            #expect(maxAbs(entry.keys, donor.keys) == 0)
            #expect(maxAbs(entry.values, donor.values) == 0)
        }

        // The block adoption is unaffected and still byte-exact.
        let (matched, prefix) = try #require(
            reader.lookup(tokens: prompt, layerKinds: sidecarLayerKinds, cacheSalt: nil))
        #expect(matched == tokenCount)
        let adopted = try #require(prefix[0])
        let donorFull = try #require(sidecarSnapshots(tokenCount: tokenCount)[0])
        #expect(maxAbs(adopted.keys, donorFull.keys) == 0)

        reader.endAdoption(tokens: prompt, matched: matched, cacheSalt: nil)
        #expect(reader.bytesInUse == 0)
        #expect(reader.stagedWindow(requestID: "req-window") == nil)
    }

    @Test("an incomplete tiling replays instead of restoring a PARTIAL window")
    func partialTilingIsRefused() async throws {
        let dir = try tempDir("sidecar-partial")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)

        let cache = makeSidecarCache(dir: dir, kek: kek, clock: clock)
        defer { cache.close() }
        // A donor that stopped mid-block: window [45, 61) covers block 6 only,
        // so the window ending at 64 can never be assembled from it alone.
        cache.donate(
            requestID: nil,
            tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            windowSnapshots: sidecarWindows(base: 45),
            layerKinds: sidecarLayerKinds,
            cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 9))
        await cache.waitForWritesForTesting()
        #expect(cache.stats().windowSidecarsWritten == 1)

        let staged = await cache.stage(
            requestID: "req-partial", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged, "the block run still adopts")
        #expect(cache.stagedWindow(requestID: "req-partial") == nil)
        #expect(cache.stats().windowsRestored == 0)
    }

    @Test("two donors straddling a boundary tile its window; the second completes it")
    func donorsTileTheWindow() async throws {
        let dir = try tempDir("sidecar-tile")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)
        let snapshots = sidecarSnapshots(tokenCount: tokenCount)

        let cache = makeSidecarCache(dir: dir, kek: kek, clock: clock)
        defer { cache.close() }
        // Donor A stopped at 61: covers block 6 ([48, 56)).
        cache.donate(
            requestID: nil, tokens: tokens, snapshots: snapshots,
            windowSnapshots: sidecarWindows(base: 45),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 9))
        await cache.waitForWritesForTesting()
        #expect(cache.stagedWindow(requestID: "none") == nil)

        // Donor B stopped at 68: covers block 7 ([56, 64)). Same prefix, so its
        // eight blocks dedupe — only the missing sidecar is written.
        cache.donate(
            requestID: nil, tokens: tokens, snapshots: snapshots,
            windowSnapshots: sidecarWindows(base: 52),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 10))
        await cache.waitForWritesForTesting()
        #expect(cache.stats().windowSidecarsWritten == 2)

        let staged = await cache.stage(
            requestID: "req-tiled", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged)
        let restored = try #require(cache.stagedWindow(requestID: "req-tiled"))
        // Block 6 came from donor A (base 45 ⇒ offset 3 into its payload),
        // block 7 from donor B (base 52 ⇒ offset 4).
        let a = try #require(sidecarWindows(base: 45)[1])
        let b = try #require(sidecarWindows(base: 52)[1])
        let entry = try #require(restored[1])
        #expect(entry.base == 48)
        #expect(maxAbs(
            entry.keys[.ellipsis, 0 ..< 8, 0...],
            a.keys[.ellipsis, 3 ..< 11, 0...]) == 0)
        #expect(maxAbs(
            entry.keys[.ellipsis, 8 ..< 16, 0...],
            b.keys[.ellipsis, 4 ..< 12, 0...]) == 0)
    }

    @Test("a corrupted sidecar drops the window only; the block adoption stands")
    func corruptSidecarDegradesToReplay() async throws {
        let dir = try tempDir("sidecar-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)

        let writer = makeSidecarCache(dir: dir, kek: kek, clock: clock)
        writer.donate(
            requestID: nil, tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            windowSnapshots: sidecarWindows(base: 48),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(writer, atLeast: 10))
        await writer.waitForWritesForTesting()
        writer.close()

        // Flip one byte of the LAST sidecar's ciphertext body.
        let keys = SSDLookupKeys(kek: kek)
        let hasher = CBv2BlockHasher(
            blockSize: sidecarBlockSize,
            promptContractID: "sidecar-prompt-contract",
            scopeID: "")
        let hashes = hasher.chainHashes(tokens: tokens)
        let victim = SSDBlockStore.fileURL(
            root: dir,
            tag16Hex: SSDLookupKeys.hex(
                keys.windowTag16(chainHash: hashes[7], cacheSalt: "")))
        var bytes = try Data(contentsOf: victim)
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: victim)

        let reader = makeSidecarCache(dir: dir, kek: kek, clock: clock)
        defer { reader.close() }
        reader.scanOnDisk()
        let staged = await reader.stage(
            requestID: "req-corrupt", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged, "corruption in an accelerator must not cost the block run")
        #expect(staged.stagedTokens == tokenCount)
        #expect(reader.stagedWindow(requestID: "req-corrupt") == nil)
        #expect(reader.stats().corruptDropped == 1)
        // Fail-closed: the unreadable sidecar is unlinked and de-indexed.
        #expect(!FileManager.default.fileExists(atPath: victim.path))
    }

    @Test("the feature is OFF by default: no geometry ⇒ no sidecars, no window")
    func disabledByDefault() async throws {
        #expect(!SSDPrefixCachePolicy.windowSidecarEnabled(environment: [:]))
        let dir = try tempDir("sidecar-off")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeSidecarCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: ClockBox(10_000),
            geometry: nil)
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)
        cache.donate(
            requestID: nil, tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            windowSnapshots: sidecarWindows(base: 48),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()
        #expect(cache.index.count == 8, "only the full-attention blocks")
        #expect(cache.stats().windowSidecarsWritten == 0)
        let staged = await cache.stage(
            requestID: "req-off", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged)
        #expect(cache.stagedWindow(requestID: "req-off") == nil)
    }

    // MARK: The production donation path

    @Test("the request-aware production donation captures windows (the feature is not inert)")
    func requestAwareDonationCapturesWindows() async throws {
        let dir = try tempDir("sidecar-request-aware")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeSidecarCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: ClockBox(10_000))
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)

        // The engine reads this BEFORE it snapshots anything, so a false here
        // means production never even builds the (200 MiB on gemma-4) window.
        #expect(cache.wantsSlidingWindowDonation)
        // Reached through the EXISTENTIAL the engine actually casts to
        // (`EngineLoopV2.enqueueDonation`): losing the conformance, or losing
        // the dispatch, makes production silently stop writing sidecars.
        let donor: any CBv2SlidingWindowDonating = cache
        donor.donate(
            requestID: CBv2RequestID(41),
            tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            slidingSnapshots: engineSlidingSnapshots(base: 48),
            layerKinds: sidecarLayerKinds,
            cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 10))
        await cache.waitForWritesForTesting()
        #expect(
            cache.stats().windowSidecarsWritten == 2,
            "the production donation overload must persist the terminal tiling")

        // …and the window it wrote is the donor's, byte-exactly.
        let staged = await cache.stage(
            requestID: "req-production", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged)
        let restored = try #require(cache.stagedWindow(requestID: "req-production"))
        let donated = try #require(sidecarWindows(base: 48)[1])
        let entry = try #require(restored[1])
        #expect(entry.base == 48)
        #expect(maxAbs(entry.keys, donated.keys) == 0)
    }

    @Test("the frozen request-aware overload carries no windows — the defect this replaced")
    func frozenRequestAwareOverloadIsWindowless() async throws {
        let dir = try tempDir("sidecar-frozen-overload")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeSidecarCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: ClockBox(10_000))
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)
        // `CBv2PrefixCache`'s snapshots array is nil at every windowed layer by
        // contract, so this overload can only ever write blocks. It is pinned
        // here so nobody "fixes" the inertness by smuggling sliding rows into
        // a contract that four other conformers read as full-attention only.
        cache.donate(
            requestID: CBv2RequestID(42),
            tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            layerKinds: sidecarLayerKinds,
            cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()
        #expect(cache.index.count == 8)
        #expect(cache.stats().windowSidecarsWritten == 0)
    }

    @Test("a cache without sidecars tells the engine not to snapshot sliding rows")
    func donorSeamIsSilentWhenDisabled() throws {
        let dir = try tempDir("sidecar-no-donor")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = makeSidecarCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: ClockBox(10_000),
            geometry: nil)
        defer { cache.close() }
        #expect(
            !cache.wantsSlidingWindowDonation,
            "the default build must not pay for a window nobody persists")
    }

    // MARK: Replay bound

    @Test("a restored window does not shorten the replay bound it advertises")
    func aRestoredWindowDoesNotShortenTheBound() async throws {
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)

        /// `donorBase` 48 tiles the terminal window ([48,64) ⇒ blocks 6+7);
        /// 45 covers block 6 only, so boundary 64 can never be restored.
        func savedTokens(donorBase: Int) async throws -> Int {
            let dir = try tempDir("sidecar-bound-\(donorBase)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let cache = makeSidecarCache(
                dir: dir, kek: kek, clock: clock, adoptionBound: 24)
            defer { cache.close() }
            cache.donate(
                requestID: nil, tokens: tokens,
                snapshots: sidecarSnapshots(tokenCount: tokenCount),
                windowSnapshots: sidecarWindows(base: donorBase),
                layerKinds: sidecarLayerKinds, cacheSalt: nil)
            #expect(await waitForIndexCount(cache, atLeast: donorBase == 48 ? 10 : 9))
            await cache.waitForWritesForTesting()
            let staged = await cache.stage(
                requestID: "req-bound-\(donorBase)", promptTokens: tokens + [7], cacheScope: "")
            guard case .staged(let matched, let saved, _) = staged.disposition else {
                Issue.record("expected a staged run, got \(staged.disposition)")
                return -1
            }
            #expect(matched == tokenCount, "the block run adopts either way")
            // The window IS restored for the complete tiling and not for the
            // incomplete one — the read path still does its job.
            #expect((cache.stagedWindow(requestID: "req-bound-\(donorBase)") != nil)
                == (donorBase == 48))
            return saved
        }

        // BOTH are charged the conservative 24. WS-4.2 once let the complete
        // tiling advertise a zero replay and report all 64 tokens saved; no row
        // in this repo can install a restored window, so that number was a lie
        // the adopter then paid for in full. A restored window is a persisted
        // ARTEFACT, not yet a shorter replay, and this pins the difference.
        #expect(try await savedTokens(donorBase: 48) == tokenCount - 24)
        #expect(try await savedTokens(donorBase: 45) == tokenCount - 24)
    }

    // MARK: Endurance

    @Test("a nearly-drained write bucket funds the required blocks, never the sidecars")
    func sidecarsNeverStarveTheBlocks() async throws {
        let dir = try tempDir("sidecar-endurance")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tokens = Array(0 ..< tokenCount)
        // Measure the required block files, including their encryption framing.
        // The remaining 512 B cannot fund even one 1024 B sidecar payload.
        let baselineDir = try tempDir("sidecar-endurance-baseline")
        defer { try? FileManager.default.removeItem(at: baselineDir) }
        let baseline = makeSidecarCache(
            dir: baselineDir, kek: SymmetricKey(size: .bits256), clock: ClockBox(10_000))
        defer { baseline.close() }
        baseline.donate(
            tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        try #require(await waitForIndexCount(baseline, atLeast: 8))
        await baseline.waitForWritesForTesting()
        let requiredBlockBytes = baseline.stats().bytesWritten
        try #require(baseline.stats().blocksWritten == 8)
        await baseline.closeAndWait()
        let cache = makeSidecarCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: ClockBox(10_000),
            maxWriteBytesPerDay: requiredBlockBytes + 512)
        defer { cache.close() }
        cache.donate(
            requestID: nil, tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            windowSnapshots: sidecarWindows(base: 48),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()

        // When the whole donation does not fit, `SSDWriteBehind.consume`
        // charges the bucket per entry IN ARRAY ORDER, so whoever is queued
        // first spends the allowance. The prefix
        // blocks are the thing the sidecars can only accelerate, so they win:
        // all 8 land. Queued the other way round, the sidecars would spend
        // bytes that belong to the required block run.
        #expect(cache.stats().blocksWritten == 8, "every required block is funded")
        #expect(cache.stats().bytesWritten == requiredBlockBytes)
        #expect(
            cache.stats().windowSidecarsWritten == 0,
            "the optional accelerator yields to the blocks it depends on")
        // …and the refused sidecars were never EXTRACTED: the pre-check runs
        // before the device slice / eval / host copy, so nothing was
        // materialized only to be dropped, and no tag is stranded in flight.
        #expect(cache.stats().donationsDropped == 0)
        #expect(dbk3Files(under: dir).count == 8)

        // The block run still adopts; only the window is missing.
        let staged = await cache.stage(
            requestID: "req-endurance", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged)
        #expect(cache.stagedWindow(requestID: "req-endurance") == nil)
    }

    @Test("re-donating a covered boundary refreshes its sidecars, not just its blocks")
    func donationRefreshesReusedSidecars() async throws {
        let dir = try tempDir("sidecar-refresh")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        let cache = makeSidecarCache(
            dir: dir, kek: SymmetricKey(size: .bits256), clock: clock)
        defer { cache.close() }
        let tokens = Array(0 ..< tokenCount)
        let snapshots = sidecarSnapshots(tokenCount: tokenCount)

        cache.donate(
            requestID: nil, tokens: tokens, snapshots: snapshots,
            windowSnapshots: sidecarWindows(base: 48),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 10))
        await cache.waitForWritesForTesting()

        // 800 s later the same conversation donates the same prefix again.
        // Every block AND every sidecar is already durable, so nothing is
        // written — but the donation is proof of activity and must slide the
        // TTL of both. The blocks were always refreshed here; the sidecars
        // were not, so they aged out from under a still-warm run.
        clock.advance(800)
        cache.donate(
            requestID: nil, tokens: tokens, snapshots: snapshots,
            windowSnapshots: sidecarWindows(base: 48),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        await cache.waitForWritesForTesting()
        #expect(cache.stats().windowSidecarsWritten == 2, "nothing re-written")

        // 200 s more: 1,000 s since the first donation (past the 900 s TTL),
        // 200 s since the refresh. Everything must survive.
        clock.advance(200)
        cache.sweepExpiredEntries()
        #expect(
            cache.index.count == 10,
            "an unrefreshed sidecar expires under a warm block run and re-arms the replay")
        let staged = await cache.stage(
            requestID: "req-refresh", promptTokens: tokens + [7], cacheScope: "")
        #expect(staged.staged)
        #expect(cache.stagedWindow(requestID: "req-refresh") != nil)
    }

    // MARK: On-disk privacy (TB-003)

    @Test("a written sidecar's plaintext header carries no absolute token position")
    func sidecarHeaderHidesPosition() async throws {
        let dir = try tempDir("sidecar-privacy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kek = SymmetricKey(size: .bits256)
        let tokens = Array(0 ..< tokenCount)
        let cache = makeSidecarCache(dir: dir, kek: kek, clock: ClockBox(10_000))
        cache.donate(
            requestID: nil, tokens: tokens,
            snapshots: sidecarSnapshots(tokenCount: tokenCount),
            windowSnapshots: sidecarWindows(base: 48),
            layerKinds: sidecarLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 10))
        await cache.waitForWritesForTesting()
        cache.close()

        // The two sidecars written cover blocks 6 and 7 — absolute bases 48
        // and 56. Read the REAL BYTES back and prove neither appears.
        let keys = SSDLookupKeys(kek: kek)
        let hasher = CBv2BlockHasher(
            blockSize: sidecarBlockSize, promptContractID: "sidecar-prompt-contract", scopeID: "")
        let hashes = hasher.chainHashes(tokens: tokens)
        var checked = 0
        for (block, base) in [(6, 48), (7, 56)] {
            let fullTag = keys.windowTag(chainHash: hashes[block], cacheSalt: "")
            let url = SSDBlockStore.fileURL(
                root: dir,
                tag16Hex: SSDLookupKeys.hex(fullTag.prefix(SSDLookupKeys.truncatedTagLength)))
            let bytes = try Data(contentsOf: url)
            let metadataBytes = try #require(dbk3PlaintextMetadataJSON(bytes))
            let json = try #require(String(data: metadataBytes, encoding: .utf8))

            // 1. No raw position key, and no decimal position anywhere in the
            //    plaintext header once the opaque commitment is removed.
            #expect(!json.contains("\"windowBase\":"))
            let commitment = keys.windowBaseCommitmentHex(windowTag: fullTag, base: base)
            // Opaque by construction: a full-width SHA-256 MAC in lowercase
            // hex, so the field itself cannot BE the position in disguise.
            #expect(SSDBlockStore.isLowerHex(commitment, count: 64))
            #expect(json.contains(commitment), "the commitment is what binds the position")
            let withoutCommitment = json.replacingOccurrences(of: commitment, with: "")
            for position in [48, 56, tokenCount] {
                #expect(
                    !withoutCommitment.contains(":\(position)")
                        && !withoutCommitment.contains(",\(position)"),
                    "absolute position \(position) leaked into the plaintext header")
            }
            // 2. The accepted plaintext discriminator, kept deliberately: it
            //    says only "sliding-window sidecar", which the chunk
            //    descriptors (sliding layer indices + shapes, already public
            //    architecture) reveal regardless.
            #expect(json.contains("\"windowKind\":\"sliding-window-v1\""))
            // 3. The commitment still BINDS: the same file cannot pass the
            //    anti-splice check at the neighbouring boundary.
            let metadata = try SSDBlockStore.readMetadataOnly(from: url)
            #expect(SSDWindowSidecar.isBound(
                metadata, expectedBaseTag: commitment, geometry: sidecarGeometry()))
            #expect(!SSDWindowSidecar.isBound(
                metadata,
                expectedBaseTag: keys.windowBaseCommitmentHex(
                    windowTag: fullTag, base: base + sidecarBlockSize),
                geometry: sidecarGeometry()))
            checked += 1
        }
        #expect(checked == 2)
    }

    @Test("the contiguous windowed ring conforms to the donor seam WS-4.1 freezes")
    func contiguousDonorSeam() {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let row = CBv2WindowedSequenceKV(
            window: sidecarWindow, kvHeads: fixtureKVHeads, headDim: fixtureHeadDim)
        #expect(row.windowSnapshot() == nil, "empty row")
        let shape = [1, fixtureKVHeads, 24, fixtureHeadDim]
        let chunk = MLXArray(0 ..< shape.reduce(1, *)).reshaped(shape).asType(.float16)
        eval(chunk)
        _ = row.update(keys: chunk, values: chunk)
        let snapshot = try! #require(row.windowSnapshot())
        // 24 tokens written into a 16-slot ring ⇒ the window is [8, 24).
        #expect(snapshot.keys.dim(2) == sidecarWindow)
        #expect(snapshot.base == 24 - sidecarWindow)
        #expect(maxAbs(snapshot.keys, chunk[.ellipsis, 8 ..< 24, 0...]) == 0)
    }

    // MARK: Economics

    @Test("gemma-4 sidecar economics: 10:1 sliding:full, 200 MiB read, 140 ms planned")
    func gemmaEconomics() throws {
        let sliding = CBv2LayerKind(
            attention: .slidingWindow(1024), headDim: 256, kvHeads: 8, queryHeads: 16)
        let full = CBv2LayerKind(attention: .full, headDim: 512, kvHeads: 2, queryHeads: 16)
        let gemma = (0 ..< 5).flatMap { _ in Array(repeating: sliding, count: 5) + [full] }
        let geometry = try #require(
            SSDWindowSidecarGeometry.derive(layerKinds: gemma, blockSize: 256))
        #expect(geometry.layers.count == 25)
        #expect(geometry.blocksPerWindow == 4)

        // One sidecar = 50 MiB; the full-attention block it rides beside is
        // 5 MiB. That 10:1 is the real economics of WS-4.2 and it is a
        // property of gemma-4's geometry (25 × 8 × 256 sliding against
        // 5 × 2 × 512 full), not of this format.
        let sidecarBytes = geometry.bytesPerBlock(elementSize: 2)
        #expect(sidecarBytes == 52_428_800)
        var fullBlockBytes = 0
        for kind in gemma where kind.attention == .full {
            fullBlockBytes += 2 * kind.kvHeads * 256 * kind.headDim * 2
        }
        #expect(fullBlockBytes == 5_242_880)
        #expect(sidecarBytes / fullBlockBytes == 10)

        // "read-terminal-four": one adoption reads `blocksPerWindow` sidecars
        // = 200 MiB, which the conservative 1.5 GB/s planner costs at 140 ms
        // against the 1,000 ms stage budget, and which fits the 1 GiB
        // per-adoption cap with room for 164 blocks (41,984 tokens) of prefix.
        let windowReadBytes = sidecarBytes * geometry.blocksPerWindow
        #expect(windowReadBytes == 209_715_200)
        #expect(SSDPrefixCachePolicy.estimatedStageMillis(bytes: windowReadBytes) == 140)
        #expect(SSDPrefixCachePolicy.estimatedStageMillis(bytes: windowReadBytes)
            < SSDPrefixCachePolicy.defaultMaxStageMillis)
        let blocksLeft =
            (SSDPrefixCachePolicy.defaultMaxStageBytes - windowReadBytes) / fullBlockBytes
        #expect(blocksLeft == 164)
    }

    @Test("staging a window costs the sidecar read and nothing structural")
    func stageDelta() async throws {
        let kek = SymmetricKey(size: .bits256)
        let clock = ClockBox(10_000)
        let tokens = Array(0 ..< tokenCount)

        func stageMs(withSidecar: Bool) async throws -> Double {
            let dir = try tempDir("sidecar-delta-\(withSidecar)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let geometry = withSidecar ? sidecarGeometry() : nil
            let cache = makeSidecarCache(
                dir: dir, kek: kek, clock: clock, geometry: geometry)
            defer { cache.close() }
            cache.donate(
                requestID: nil, tokens: tokens,
                snapshots: sidecarSnapshots(tokenCount: tokenCount),
                windowSnapshots: sidecarWindows(base: 48),
                layerKinds: sidecarLayerKinds, cacheSalt: nil)
            #expect(await waitForIndexCount(cache, atLeast: withSidecar ? 10 : 8))
            await cache.waitForWritesForTesting()
            let staged = await cache.stage(
                requestID: "req-delta", promptTokens: tokens + [7], cacheScope: "")
            #expect(staged.staged)
            #expect((cache.stagedWindow(requestID: "req-delta") != nil) == withSidecar)
            return staged.stageMs
        }

        let cold = try await stageMs(withSidecar: false)
        let warm = try await stageMs(withSidecar: true)
        // The sidecar read is bounded work on the same pipeline, not a new
        // phase: it must stay well inside the stage deadline.
        #expect(warm < Double(SSDPrefixCachePolicy.defaultMaxStageMillis))
        #expect(cold < Double(SSDPrefixCachePolicy.defaultMaxStageMillis))
    }
}

// The counters are process-wide: every test that reads them runs in one serialized suite.
extension MemoryOnlySSDTierTests {
    @Test("a memory-only receipt never adopts, stages or donates on the attention tier")
    func memoryOnlyReceiptIsRefused() async throws {
        let dir = try tempDir("memory-only")
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = ClockBox(10_000)
        let cache = makeCache(dir: dir, kek: SymmetricKey(size: .bits256), clock: clock)
        defer { cache.close() }
        let tokens = Array(0 ..< 64)
        // A peer's blocks on disk and staged in RAM, under the same (unscoped) salt.
        cache.donate(tokens: tokens, snapshots: fixtureSnapshots(tokenCount: tokens.count),
                     layerKinds: fixtureLayerKinds, cacheSalt: nil)
        #expect(await waitForIndexCount(cache, atLeast: 8))
        await cache.waitForWritesForTesting()
        #expect((await cache.stage(requestID: CBv2RequestID(5), promptTokens: tokens + [1], cacheScope: "")).staged)
        let before = dbk3Files(under: dir).count
        let counters = RequestCachePolicyCounters.shared.snapshot

        let marked = CBv2RequestID(5 | MemoryOnlyReceipt.bit)
        #expect(cache.lookup(requestID: marked, tokens: tokens + [1], layerKinds: fixtureLayerKinds, cacheSalt: nil) == nil)
        cache.donate(requestID: marked, tokens: Array(500 ..< 564),
                     snapshots: fixtureSnapshots(tokenCount: 64, seed: 3), layerKinds: fixtureLayerKinds, cacheSalt: nil)
        cache.donate(requestID: marked, tokens: Array(600 ..< 664),
                     snapshots: fixtureSnapshots(tokenCount: 64, seed: 4),
                     slidingSnapshots: [nil, nil], layerKinds: fixtureLayerKinds, cacheSalt: nil)
        let staged = await cache.stage(requestID: marked, promptTokens: Array(500 ..< 565), cacheScope: "")
        await cache.waitForWritesForTesting()
        let after = RequestCachePolicyCounters.shared.snapshot

        #expect(staged.disposition == .skippedPolicy)
        #expect(dbk3Files(under: dir).count == before, "nothing was written for the memory-only receipt")
        #expect(after.ssdRefusals - counters.ssdRefusals == 3)
        // `stage` is a bridge-only path: reaching it counts as a touch, refused there.
        #expect(after.ssdTierTouches - counters.ssdTierTouches == 1)
        cache.completeStaging(requestID: CBv2RequestID(5))
    }
}
