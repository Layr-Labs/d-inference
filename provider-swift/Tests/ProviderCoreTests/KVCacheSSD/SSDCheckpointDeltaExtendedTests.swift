import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// Pure-CPU verification of incremental delta checkpoints for Qwen4 QSA
/// manifests (`indexKeys`, `indexPositions`, `pooledIndexKeys`) and native
/// historical attention manifests (`historicalAttentionLayout`), including
/// end-to-end DBK3 encrypted chain streaming with unread ancestor skips.
@Suite("Delta complete checkpoints: Qwen4 QSA and native historical")
struct SSDCheckpointDeltaExtendedTests {
    private static let identity = CBv2CompleteCheckpointIdentity(
        modelAggregateHash: String(repeating: "a", count: 64),
        promptContractID: String(repeating: "b", count: 64),
        buildID: String(repeating: "c", count: 64),
        numericsFingerprint: String(repeating: "d", count: 64))

    /// Deterministic raw bytes for one tensor so full vs delta chains are
    /// checked byte-for-byte without touching MLX or Metal.
    private static func tensorBytes(
        descriptor: CBv2CheckpointTensorDescriptor,
        position: Int,
        seed: UInt32,
        prefixTokens: [Int]
    ) -> Data {
        if descriptor.role == .assistantTokens {
            var data = Data(capacity: descriptor.byteCount)
            let count = descriptor.byteCount / 4
            for token in prefixTokens.suffix(count) {
                var value = Int32(truncatingIfNeeded: token).littleEndian
                withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
            }
            return data
        }
        var data = Data(count: descriptor.byteCount)
        let elementBytes = descriptor.dtype.mlxDType.size
        data.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            switch descriptor.role {
            case .keys, .values:
                let heads = descriptor.shape[1]
                let rows = descriptor.shape[2]
                let rowBytes = descriptor.shape[3] * elementBytes
                let isWindow = rows < position
                for h in 0..<heads {
                    for r in 0..<rows {
                        // Causal full rows depend only on absolute token index `r`;
                        // sliding windows depend on the shifting window ending at `position`.
                        let tokenIndex = isWindow ? (position - rows + r) : r
                        for b in 0..<rowBytes {
                            let idx = (h * rows + r) * rowBytes + b
                            dst[idx] = UInt8((Int(seed) + h * 17 + tokenIndex * 31 + b * 7) & 0xFF)
                        }
                    }
                }
            case .assistantHidden, .indexKeys, .indexPositions:
                let rows = descriptor.shape[1]
                let rowBytes = descriptor.byteCount / rows
                for r in 0..<rows {
                    for b in 0..<rowBytes {
                        dst[r * rowBytes + b] = UInt8((Int(seed) + r * 29 + b * 13) & 0xFF)
                    }
                }
            default:
                // Replaced-whole tensors depend on `position` to prove the leaf's copy wins.
                for i in 0..<descriptor.byteCount {
                    dst[i] = UInt8((Int(seed) + position * 5 + i * 11) & 0xFF)
                }
            }
        }
        return data
    }

    /// Writes a chain of encrypted DBK3 files (1 root + N deltas), reads them
    /// back via `SSDBlockChunkCursor` and `SSDCheckpointDeltaLayout.steps`, and
    /// returns the reconstructed leaf tensors alongside total bytes read.
    private static func writeAndReplayChain(
        manifests: [CBv2CompleteCheckpointManifest],
        tensorData: [[Data]],
        backendLayout: String
    ) throws -> (reconstructed: [Data], writtenSizes: [Int], bytesRead: Int) {
        let root = try SSDTestDirectory.parent()
            .appendingPathComponent("delta-cpu-\(UUID().uuidString)", isDirectory: true)
        let modelRoot = root.appendingPathComponent("0123456789ab", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        defer { try? FileManager.default.removeItem(at: root) }

        let key = SymmetricKey(size: .bits256)
        let lookupKeys = SSDLookupKeys(kek: key)
        var urls: [URL] = []
        var tags: [Data] = []
        var parents: [SSDHybridCheckpointEnvelope.Parent] = []
        var envelopes: [SSDHybridCheckpointEnvelope] = []
        var writtenSizes: [Int] = []

        for (index, manifest) in manifests.enumerated() {
            let parent = parents.last
            let envelope = try SSDHybridCheckpointEnvelope(
                manifest: manifest, lookupKeys: lookupKeys,
                maximumPlaintextBytes: 64 << 20, parent: parent)
            let tag = lookupKeys.checkpointTag(
                chainHash: Data(repeating: UInt8(index + 1), count: 32),
                cacheSalt: manifest.cacheSalt ?? "")
            let metadata = envelope.metadata(
                tag: tag, identity: manifest.identity, createdAt: 1_000 + Int64(index),
                backendLayout: backendLayout)
            let url = SSDBlockStore.fileURL(root: modelRoot, tag16Hex: Data(tag.prefix(16)).hexString)
            let written = try SSDBlockStore.writeStreaming(
                to: url, metadata: metadata, kekKey: key,
                maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
                strictFsync: false) { chunkIndex in
                    if chunkIndex == 0 { return envelope.manifestBytes }
                    let segment = envelope.segments[chunkIndex - 1]
                    let offset = envelope.completeOffset(of: segment)
                    let slice = tensorData[index][segment.tensor].subdata(in: offset..<(offset + segment.bytes))
                    return try SSDHybridCheckpointEnvelope.storedSegment(
                        slice, manifest: manifest, tensor: segment.tensor, offset: offset)
                }
            let header = try SSDBlockStore.readHeaderOnly(from: url)
            let commitment = lookupKeys.checkpointParentCommitmentHex(parentTag: tag, parentFileIV: header.fileIV)
            parents.append(.init(tag16: Data(tag.prefix(16)), manifest: manifest, commitment: commitment))
            envelopes.append(envelope)
            urls.append(url)
            tags.append(tag)
            writtenSizes.append(written)
        }

        // Stream back through `SSDBlockChunkCursor`, skipping replaced ancestor chunks unread.
        var bytesRead = 0
        var cursors: [SSDBlockChunkCursor] = []
        for index in manifests.indices {
            let cursor = try SSDBlockChunkCursor(
                url: urls[index], kekKey: key,
                maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
                maximumPlaintextBytes: 64 << 20, tracksIdentity: index == manifests.count - 1,
                onBytesRead: { bytesRead += $0 }, validateMetadata: { _ in })
            _ = try cursor.next()  // manifest chunk 0
            cursors.append(cursor)
        }
        let steps = SSDCheckpointDeltaLayout.steps(
            root: manifests[0], deltas: envelopes.compactMap(\.delta))
        var buffers = Array(repeating: Data(), count: cursors.count)
        var offsets = Array(repeating: 0, count: cursors.count)
        let leaf = manifests.last!
        var reconstructed = leaf.tensors.map { _ in Data() }
        for (tensorIndex, tensorSteps) in steps.enumerated() {
            var tensorOffset = 0
            for step in tensorSteps {
                var remaining = step.bytes
                let f = step.file
                while remaining > 0 {
                    if offsets[f] == buffers[f].count {
                        let chunkSize = cursors[f].metadata.chunkPlaintextSizes[cursors[f].nextIndex]
                        let skip = !step.take && chunkSize <= remaining
                        buffers[f] = try cursors[f].next(skip: skip) ?? Data()
                        offsets[f] = 0
                        if skip { remaining -= chunkSize; continue }
                    }
                    let takeCount = min(remaining, buffers[f].count - offsets[f])
                    if step.take {
                        let piece = takeCount == buffers[f].count
                            ? buffers[f]
                            : buffers[f].subdata(in: offsets[f]..<(offsets[f] + takeCount))
                        let tokens = try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                            manifest: leaf, tensor: tensorIndex, offset: tensorOffset, count: piece.count)
                        reconstructed[tensorIndex].append(tokens ?? piece)
                        tensorOffset += piece.count
                    }
                    offsets[f] += takeCount
                    remaining -= takeCount
                }
            }
        }
        for (f, cursor) in cursors.enumerated() {
            #expect(offsets[f] == buffers[f].count)
            _ = try cursor.finish(requireEOF: true)
        }
        return (reconstructed, writtenSizes, bytesRead)
    }

    @Test("Qwen4 QSA manifests write deltas for K/V, indexKeys, indexPositions, and MTP history while replacing pooledIndexKeys")
    func qwen4QSADeltaChain() throws {
        let tokens = (0..<1024).map { ($0 * 7 + 3) % 50_000 }
        func manifest(_ position: Int) throws -> CBv2CompleteCheckpointManifest {
            let pooledBlocks = position / 64
            return CBv2CompleteCheckpointManifest(
                identity: Self.identity, position: position, chunkSize: 256,
                prefixTokens: Array(tokens.prefix(position)), cacheSalt: "tenant-qwen4",
                assistantCodecID: "qwen4-hc-residual-history-v1:rectangular",
                tensors: [
                    try .init(role: .keys, layer: 0, shape: [1, 2, position, 64], dtype: .bfloat16),
                    try .init(role: .values, layer: 0, shape: [1, 2, position, 64], dtype: .bfloat16),
                    try .init(role: .convolution, layer: 1, shape: [1, 3, 64], dtype: .bfloat16),
                    try .init(role: .recurrent, layer: 1, shape: [1, 4, 16, 16], dtype: .float32),
                    try .init(role: .indexKeys, layer: 0, shape: [1, position, 32], dtype: .bfloat16),
                    try .init(role: .indexPositions, layer: 0, shape: [1, position], dtype: .int32),
                    try .init(role: .pooledIndexKeys, layer: 0, shape: [1, pooledBlocks, 32], dtype: .bfloat16),
                    try .init(role: .assistantHidden, shape: [1, position - 1, 64], dtype: .bfloat16),
                    try .init(role: .assistantTokens, shape: [1, position - 1], dtype: .int32),
                    try .init(role: .assistantFrontier, shape: [1, 1, 64], dtype: .bfloat16),
                ],
                backendLayout: CBv2CompleteCheckpointManifest.pagedLayout)
        }

        let m256 = try manifest(256)
        let m512 = try manifest(512)
        let m768 = try manifest(768)
        let d1 = try #require(SSDCheckpointDeltaLayout(parent: m256, child: m512))
        #expect(d1.tensors[0].rows == .init(blocks: 2, start: 256, stored: 256, rowBytes: 128))  // keys
        #expect(d1.tensors[1].rows == .init(blocks: 2, start: 256, stored: 256, rowBytes: 128))  // values
        #expect(d1.tensors[2].rows == nil)                                                        // conv
        #expect(d1.tensors[3].rows == nil)                                                        // recurrent
        #expect(d1.tensors[4].rows == .init(blocks: 1, start: 256, stored: 256, rowBytes: 64))   // indexKeys
        #expect(d1.tensors[5].rows == .init(blocks: 1, start: 256, stored: 256, rowBytes: 4))    // indexPositions
        #expect(d1.tensors[6].rows == nil)                                                        // pooledIndexKeys (grew 4 -> 8)
        #expect(d1.tensors[7].rows == .init(blocks: 1, start: 255, stored: 256, rowBytes: 128))  // assistantHidden
        #expect(d1.tensors[8].rows == .init(blocks: 1, start: 255, stored: 256, rowBytes: 4))    // assistantTokens
        #expect(d1.tensors[9].rows == nil)                                                        // assistantFrontier

        let manifests = [m256, m512, m768]
        let rawTensors = manifests.map { m in
            m.tensors.enumerated().map { idx, desc in
                Self.tensorBytes(descriptor: desc, position: m.position, seed: UInt32(idx + 1), prefixTokens: m.prefixTokens)
            }
        }
        let replay = try Self.writeAndReplayChain(
            manifests: manifests, tensorData: rawTensors,
            backendLayout: CBv2CompleteCheckpointManifest.pagedLayout)
        #expect(replay.reconstructed == rawTensors[2])
        // Delta files must be substantially smaller than a full 768-token checkpoint.
        let fullLeafBytes = m768.tensors.reduce(0) { $0 + $1.byteCount }
        #expect(replay.writtenSizes[2] < fullLeafBytes / 2)

        // Media [3, 1, position] indexPositions is refused (only text [1, position] is delta-eligible).
        var mediaParentTensors = m256.tensors
        var mediaChildTensors = m512.tensors
        mediaParentTensors[5] = try .init(role: .indexPositions, layer: 0, shape: [3, 1, 256], dtype: .int32)
        mediaChildTensors[5] = try .init(role: .indexPositions, layer: 0, shape: [3, 1, 512], dtype: .int32)
        let mediaParent = CBv2CompleteCheckpointManifest(
            identity: m256.identity, position: m256.position, chunkSize: m256.chunkSize,
            prefixTokens: m256.prefixTokens, cacheSalt: m256.cacheSalt,
            assistantCodecID: m256.assistantCodecID, tensors: mediaParentTensors,
            backendLayout: m256.backendLayout)
        let mediaChild = CBv2CompleteCheckpointManifest(
            identity: m512.identity, position: m512.position, chunkSize: m512.chunkSize,
            prefixTokens: m512.prefixTokens, cacheSalt: m512.cacheSalt,
            assistantCodecID: m512.assistantCodecID, tensors: mediaChildTensors,
            backendLayout: m512.backendLayout)
        #expect(SSDCheckpointDeltaLayout(parent: mediaParent, child: mediaChild) == nil)
    }

    @Test("Native historicalAttentionLayout deltas full-attention KV and replaces sliding-window KV with unread skips")
    func nativeHistoricalAttentionDeltaChain() throws {
        let tokens = (0..<3072).map { ($0 * 13 + 5) % 60_000 }
        let kinds = [
            CBv2LayerKind(attention: .slidingWindow(1024), headDim: 64, kvHeads: 2, queryHeads: 4, modelLayerIndex: 0),
            CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4, modelLayerIndex: 1),
            CBv2LayerKind(attention: .slidingWindow(1024), sharesKVWithLayer: 0,
                          headDim: 64, kvHeads: 2, queryHeads: 4, modelLayerIndex: 2),
        ]
        let layers = try CBv2CheckpointAttentionLayer.resolve(
            layerKinds: kinds, dtypes: [.bfloat16, .bfloat16, .bfloat16])

        func manifest(_ position: Int, attentionLayers: [CBv2CheckpointAttentionLayer]? = layers) throws -> CBv2CompleteCheckpointManifest {
            let windowLen = min(1024, position)
            return CBv2CompleteCheckpointManifest(
                identity: Self.identity, position: position, chunkSize: 512,
                prefixTokens: Array(tokens.prefix(position)), cacheSalt: "tenant-gemma",
                assistantCodecID: nil,
                tensors: [
                    try .init(role: .keys, layer: 0, shape: [1, 2, windowLen, 64], dtype: .bfloat16),
                    try .init(role: .values, layer: 0, shape: [1, 2, windowLen, 64], dtype: .bfloat16),
                    try .init(role: .keys, layer: 1, shape: [1, 2, position, 64], dtype: .bfloat16),
                    try .init(role: .values, layer: 1, shape: [1, 2, position, 64], dtype: .bfloat16),
                ],
                backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout,
                attentionLayers: attentionLayers)
        }

        let m512 = try manifest(512)
        let m1024 = try manifest(1024)
        let m2048 = try manifest(2048)

        let d1 = try #require(SSDCheckpointDeltaLayout(parent: m512, child: m1024))
        #expect(d1.tensors[0].rows == nil && d1.tensors[1].rows == nil)  // sliding window: whole in leaf
        #expect(d1.tensors[2].rows == .init(blocks: 2, start: 512, stored: 512, rowBytes: 128))
        #expect(d1.tensors[3].rows == .init(blocks: 2, start: 512, stored: 512, rowBytes: 128))

        let d2 = try #require(SSDCheckpointDeltaLayout(parent: m1024, child: m2048))
        #expect(d2.tensors[0].rows == nil && d2.tensors[1].rows == nil)
        #expect(d2.tensors[2].rows == .init(blocks: 2, start: 1024, stored: 1024, rowBytes: 128))
        #expect(d2.tensors[3].rows == .init(blocks: 2, start: 1024, stored: 1024, rowBytes: 128))

        let manifests = [m512, m1024, m2048]
        let rawTensors = manifests.map { m in
            m.tensors.enumerated().map { idx, desc in
                Self.tensorBytes(descriptor: desc, position: m.position, seed: UInt32(idx + 10), prefixTokens: m.prefixTokens)
            }
        }
        let replay = try Self.writeAndReplayChain(
            manifests: manifests, tensorData: rawTensors,
            backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout)
        #expect(replay.reconstructed == rawTensors[2])
        // Ancestor sliding-window chunks (512 + 1024 tokens × K + V) were skipped unread:
        // total bytes read must be strictly less than the sum of all 3 written files.
        let totalWritten = replay.writtenSizes.reduce(0, +)
        let ancestorWindowBytes = m512.tensors[0].byteCount * 2 + m1024.tensors[0].byteCount * 2
        #expect(replay.bytesRead <= totalWritten - ancestorWindowBytes + 4096)

        // Missing/mismatched attentionLayers or lossy quantized layout stays refused.
        #expect(SSDCheckpointDeltaLayout(parent: try manifest(512, attentionLayers: nil), child: try manifest(1024, attentionLayers: nil)) == nil)
        let otherLayers = try CBv2CheckpointAttentionLayer.resolve(
            layerKinds: [
                CBv2LayerKind(attention: .slidingWindow(512), headDim: 64, kvHeads: 2, queryHeads: 4, modelLayerIndex: 0),
                CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4, modelLayerIndex: 1),
            ], dtypes: [.bfloat16, .bfloat16])
        #expect(SSDCheckpointDeltaLayout(parent: m512, child: try manifest(1024, attentionLayers: otherLayers)) == nil)
        let quantizedParent = CBv2CompleteCheckpointManifest(
            identity: m512.identity, position: m512.position, chunkSize: m512.chunkSize,
            prefixTokens: m512.prefixTokens, cacheSalt: m512.cacheSalt,
            assistantCodecID: nil, tensors: m512.tensors,
            backendLayout: CBv2CompleteCheckpointManifest.nativeQuantizedHistoricalLayout,
            attentionLayers: layers)
        let quantizedChild = CBv2CompleteCheckpointManifest(
            identity: m1024.identity, position: m1024.position, chunkSize: m1024.chunkSize,
            prefixTokens: m1024.prefixTokens, cacheSalt: m1024.cacheSalt,
            assistantCodecID: nil, tensors: m1024.tensors,
            backendLayout: CBv2CompleteCheckpointManifest.nativeQuantizedHistoricalLayout,
            attentionLayers: layers)
        #expect(SSDCheckpointDeltaLayout(parent: quantizedParent, child: quantizedChild) == nil)
    }

    /// Writes a chain into a real `SSDHybridCheckpointStore`, checks
    /// `SSDHybridCheckpointStore.chunkPlans` on every file, and streams the leaf
    /// through `openChain` + `streamChain(..., parallel: true / false)` without
    /// touching Metal.
    private static func verifyStoreParallelAndSequentialReplay(
        tokens: [Int],
        manifests: [CBv2CompleteCheckpointManifest],
        tensorData: [[Data]],
        backendLayout: String,
        scope: String
    ) async throws -> (
        plans: [[SSDChunkPrefetcher.Planned]],
        writtenSizes: [Int],
        parallelBytesRead: Int,
        sequentialBytesRead: Int
    ) {
        let root = try SSDTestDirectory.parent()
            .appendingPathComponent("delta-parallel-\(UUID().uuidString)", isDirectory: true)
        let modelRoot = root.appendingPathComponent("0123456789ab", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        defer { try? FileManager.default.removeItem(at: root) }

        let key = SymmetricKey(size: .bits256)
        let store = SSDHybridCheckpointStore(
            config: .init(
                modelId: "fixture-parallel-delta", identity: Self.identity,
                backendLayout: backendLayout, root: modelRoot, dedicatedRoot: root,
                epochStore: nil, maxReadBytes: 128 << 20, maxStageMillis: 10_000,
                minEffectiveTokens: 256, ttlSeconds: 3_600, strictFsync: false,
                nowSeconds: { 1_000 }, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
                incrementalCheckpoints: true, parallelStage: true),
            kekKey: key, kvBudget: nil, diskBudget: SSDDiskBudget(), maxWriteBytesPerDay: 1 << 30)

        let hashes = store.hashes(tokens: tokens, scope: scope)
        var parents: [SSDHybridCheckpointEnvelope.Parent] = []
        var envelopes: [SSDHybridCheckpointEnvelope] = []
        var chainTags16: [Data] = []
        var leafFullTag = Data()
        var writtenSizes: [Int] = []

        for (index, manifest) in manifests.enumerated() {
            let blockOffset = manifest.position / PrefixCachePolicy.blockSize - 1
            let fullTag = store.lookupKeys.checkpointTag(chainHash: hashes[blockOffset], cacheSalt: scope)
            let tag16 = Data(fullTag.prefix(16))
            let parent = parents.last
            let envelope = try SSDHybridCheckpointEnvelope(
                manifest: manifest, lookupKeys: store.lookupKeys,
                maximumPlaintextBytes: 128 << 20, parent: parent)
            let metadata = envelope.metadata(
                tag: fullTag, identity: manifest.identity, createdAt: 1_000 + Int64(index),
                backendLayout: backendLayout)
            let url = store.fileURL(tag16)
            let written = try SSDBlockStore.writeStreaming(
                to: url, metadata: metadata, kekKey: key,
                maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes,
                strictFsync: false) { chunkIndex in
                    if chunkIndex == 0 { return envelope.manifestBytes }
                    let segment = envelope.segments[chunkIndex - 1]
                    let offset = envelope.completeOffset(of: segment)
                    let slice = tensorData[index][segment.tensor].subdata(in: offset..<(offset + segment.bytes))
                    return try SSDHybridCheckpointEnvelope.storedSegment(
                        slice, manifest: manifest, tensor: segment.tensor, offset: offset)
                }
            let header = try SSDBlockStore.readHeaderOnly(from: url)
            let commitment = store.lookupKeys.checkpointParentCommitmentHex(
                parentTag: fullTag, parentFileIV: header.fileIV)
            store.index.insert(tag16: tag16, fileBytes: written, lastAccess: 1_000 + Int64(index), parent: parent?.tag16)
            parents.append(.init(tag16: tag16, manifest: manifest, commitment: commitment))
            envelopes.append(envelope)
            chainTags16.append(tag16)
            leafFullTag = fullTag
            writtenSizes.append(written)
        }

        let leaf = manifests.last!
        let candidate = SSDHybridCheckpointStore.ReadCandidate(
            position: leaf.position, tag: leafFullTag, chain: chainTags16,
            fileBytes: writtenSizes.reduce(0, +))

        func replay(parallel: Bool) throws -> (reconstructed: [Data], plans: [[SSDChunkPrefetcher.Planned]], bytesRead: Int) {
            let bytesRead = ReadCounter()
            var opened = try store.openChain(
                candidate, promptTokens: tokens, tracksIdentity: true, check: {},
                beforeRead: { _ in }, countRead: { bytesRead.add($0) }, blame: { _ in })
            let steps = SSDCheckpointDeltaLayout.steps(
                root: opened[0].link.manifest, deltas: opened.compactMap(\.envelope.delta))
            let plans = SSDHybridCheckpointStore.chunkPlans(
                steps: steps,
                chunkSizes: opened.map { $0.cursor.metadata.chunkPlaintextSizes },
                firstIndices: opened.map(\.consumerIndex))
            var reconstructed = leaf.tensors.map { _ in Data() }
            let authID = try store.streamChain(&opened, parallel: parallel, check: {}, blame: { _ in }) { tensor, offset, data in
                #expect(reconstructed[tensor].count == offset)
                reconstructed[tensor].append(data)
            }
            #expect(authID != nil)
            return (reconstructed, plans, bytesRead.total)
        }

        let parallelResult = try replay(parallel: true)
        let sequentialResult = try replay(parallel: false)
        #expect(parallelResult.reconstructed == tensorData.last!)
        #expect(sequentialResult.reconstructed == tensorData.last!)
        #expect(parallelResult.plans == sequentialResult.plans)
        await store.closeAndWait()
        return (parallelResult.plans, writtenSizes, parallelResult.bytesRead, sequentialResult.bytesRead)
    }

    @Test("SSDHybridCheckpointStore.streamChain(parallel: true) and chunkPlans handle growing leaf-replaced tensors")
    func parallelStreamChainAndChunkPlansOnGrowingLeafReplacedTensors() async throws {
        // 1. Native historicalAttentionLayout with multi-chunk growing sliding-window K/V
        // (2 MiB -> 4 MiB -> 8 MiB across 4 MiB DBK3 segments) plus delta full-attention K/V.
        let histTokens = (0..<1_025).map { ($0 * 17 + 9) % 50_000 }
        let kinds = [
            CBv2LayerKind(attention: .slidingWindow(1_024), headDim: 1_024, kvHeads: 4, queryHeads: 4, modelLayerIndex: 0),
            CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 2, queryHeads: 4, modelLayerIndex: 1),
        ]
        let layers = try CBv2CheckpointAttentionLayer.resolve(layerKinds: kinds, dtypes: [.bfloat16, .bfloat16])

        func histManifest(_ position: Int) throws -> CBv2CompleteCheckpointManifest {
            let windowLen = min(1_024, position)
            return CBv2CompleteCheckpointManifest(
                identity: Self.identity, position: position, chunkSize: 256,
                prefixTokens: Array(histTokens.prefix(position)), cacheSalt: "tenant-hist-par",
                assistantCodecID: nil,
                tensors: [
                    try .init(role: .keys, layer: 0, shape: [1, 4, windowLen, 1_024], dtype: .bfloat16),
                    try .init(role: .values, layer: 0, shape: [1, 4, windowLen, 1_024], dtype: .bfloat16),
                    try .init(role: .keys, layer: 1, shape: [1, 2, position, 64], dtype: .bfloat16),
                    try .init(role: .values, layer: 1, shape: [1, 2, position, 64], dtype: .bfloat16),
                ],
                backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout,
                attentionLayers: layers)
        }

        let histManifests = try [256, 512, 1_024].map(histManifest)
        let histData = histManifests.map { m in
            m.tensors.enumerated().map { idx, desc in
                Self.tensorBytes(descriptor: desc, position: m.position, seed: UInt32(idx + 21), prefixTokens: m.prefixTokens)
            }
        }
        let histReplay = try await Self.verifyStoreParallelAndSequentialReplay(
            tokens: histTokens, manifests: histManifests, tensorData: histData,
            backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout,
            scope: "tenant-hist-par")

        // File 0 (256, complete root): 2 MiB K + 2 MiB V sliding chunks skipped (chunks 1, 2);
        // complete-file segmentation packs each full K/V tensor (< 4 MiB) into 1 chunk (chunks 3, 4).
        #expect(histReplay.plans[0] == [
            .init(index: 1, skip: true), .init(index: 2, skip: true),
            .init(index: 3, skip: false), .init(index: 4, skip: false),
        ])
        // File 1 (512, delta): 4 MiB K + 4 MiB V sliding chunks skipped (chunks 1, 2); 4 per-head full K/V delta chunks taken.
        #expect(histReplay.plans[1] == [
            .init(index: 1, skip: true), .init(index: 2, skip: true),
            .init(index: 3, skip: false), .init(index: 4, skip: false),
            .init(index: 5, skip: false), .init(index: 6, skip: false),
        ])
        // File 2 (1024 leaf delta): 8 MiB K -> 2 chunks (1, 2) + 8 MiB V -> 2 chunks (3, 4) ALL taken, plus 4 full delta chunks.
        #expect(histReplay.plans[2] == (1...8).map { .init(index: $0, skip: false) })

        // Ancestor sliding windows (4 MiB in file 0 + 8 MiB in file 1 = 12 MiB) were seek-skipped unread in parallel mode.
        let histTotalWritten = histReplay.writtenSizes.reduce(0, +)
        let skippedWindowBytes = histManifests[0].tensors[0].byteCount * 2 + histManifests[1].tensors[0].byteCount * 2
        #expect(skippedWindowBytes == 12 << 20)
        #expect(histReplay.parallelBytesRead <= histTotalWritten - skippedWindowBytes + 8_192)
        #expect(histReplay.parallelBytesRead == histReplay.sequentialBytesRead)

        // 2. Qwen4 QSA (pagedLayout) with growing leaf-replaced pooledIndexKeys (4 -> 8 -> 12 pooled blocks).
        let qwenTokens = (0..<2049).map { ($0 * 11 + 5) % 50_000 }
        func qwenManifest(_ position: Int, bounded: Bool = false) throws -> CBv2CompleteCheckpointManifest {
            let pairs = bounded ? min(512, position - 1) : position - 1
            let pooledBlocks = position / 64
            return CBv2CompleteCheckpointManifest(
                identity: Self.identity, position: position, chunkSize: 256,
                prefixTokens: Array(qwenTokens.prefix(position)), cacheSalt: "tenant-qwen4-par",
                assistantCodecID: bounded ? "qwen4-hc-residual-tail-v2:rectangular:512" : "qwen4-hc-residual-history-v1:rectangular",
                tensors: [
                    try .init(role: .keys, layer: 0, shape: [1, 2, position, 64], dtype: .bfloat16),
                    try .init(role: .values, layer: 0, shape: [1, 2, position, 64], dtype: .bfloat16),
                    try .init(role: .convolution, layer: 1, shape: [1, 3, 64], dtype: .bfloat16),
                    try .init(role: .recurrent, layer: 1, shape: [1, 4, 16, 16], dtype: .float32),
                    try .init(role: .indexKeys, layer: 0, shape: [1, position, 32], dtype: .bfloat16),
                    try .init(role: .indexPositions, layer: 0, shape: [1, position], dtype: .int32),
                    try .init(role: .pooledIndexKeys, layer: 0, shape: [1, pooledBlocks, 32], dtype: .bfloat16),
                    try .init(role: .assistantHidden, shape: [1, pairs, 64], dtype: .bfloat16),
                    try .init(role: .assistantTokens, shape: [1, pairs], dtype: .int32),
                    try .init(role: .assistantFrontier, shape: [1, 1, 64], dtype: .bfloat16),
                ],
                backendLayout: CBv2CompleteCheckpointManifest.pagedLayout)
        }

        let bounded = try [512, 1024, 2048].map { try qwenManifest($0, bounded: true) }
        for (parent, child) in zip(bounded, bounded.dropFirst()) {
            let layout = try #require(SSDCheckpointDeltaLayout(parent: parent, child: child))
            #expect(layout.tensors[7].rows == nil && layout.tensors[8].rows == nil)
        }
        let tails = bounded.map { m in
            m.tensors.enumerated().map { idx, desc in
                Self.tensorBytes(descriptor: desc, position: m.position, seed: UInt32(idx + 41), prefixTokens: m.prefixTokens)
            }
        }
        _ = try await Self.verifyStoreParallelAndSequentialReplay(
            tokens: qwenTokens, manifests: bounded, tensorData: tails,
            backendLayout: CBv2CompleteCheckpointManifest.pagedLayout, scope: "tenant-qwen4-par")
        let qwenManifests = try [256, 512, 768].map { try qwenManifest($0) }
        let qwenData = qwenManifests.map { m in
            m.tensors.enumerated().map { idx, desc in
                Self.tensorBytes(descriptor: desc, position: m.position, seed: UInt32(idx + 41), prefixTokens: m.prefixTokens)
            }
        }
        let qwenReplay = try await Self.verifyStoreParallelAndSequentialReplay(
            tokens: qwenTokens, manifests: qwenManifests, tensorData: qwenData,
            backendLayout: CBv2CompleteCheckpointManifest.pagedLayout,
            scope: "tenant-qwen4-par")

        // File 0 (complete root) packs each <4 MiB K/V tensor into 1 chunk, so replaced
        // conv/recurrent/pooledIndexKeys/assistantFrontier sit at chunks [3, 4, 7, 10].
        // File 1 (delta) splits K/V per head (2 chunks each), placing replaced tensors at [5, 6, 9, 12].
        #expect(Set(qwenReplay.plans[0].filter(\.skip).map(\.index)) == [3, 4, 7, 10])
        #expect(Set(qwenReplay.plans[1].filter(\.skip).map(\.index)) == [5, 6, 9, 12])
        #expect(qwenReplay.plans[2].allSatisfy { !$0.skip })
        #expect(qwenReplay.parallelBytesRead == qwenReplay.sequentialBytesRead)
    }

    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = 0
        func add(_ count: Int) { lock.withLock { bytes += count } }
        var total: Int { lock.withLock { bytes } }
    }

    private final class ReadyPublications: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheReadyResult] = []
        func append(_ value: PrefixCacheReadyResult) { lock.withLock { values.append(value) } }
        var snapshot: [PrefixCacheReadyResult] { lock.withLock { values } }
    }

    private final class ObservedPositions: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func append(_ value: Int) { lock.withLock { values.append(value) } }
        var snapshot: [Int] { lock.withLock { values } }
    }

    @Test("tight maxStageMillis falls back from over-cap historical delta chain to standalone and publishReady honors caps")
    func tightMaxStageMillisFallsBackToStandaloneAndPublishReadyHonorsCaps() async throws {
        // Sliding-window K+V is 2.10 MB per file (1 MiB each); full-attention K+V is 262 KB at 1024
        // and 524 KB at 2048. At conservative 1.5 GB/s:
        // - Standalone Turn 1 (1024): ~2.36 MB -> estimatedStageMillis == 2 ms (fits maxStageMillis = 2)
        // - Standalone Turn 2 (2048): ~2.62 MB -> estimatedStageMillis == 2 ms (fits maxStageMillis = 2)
        // - Delta chain [1024, 2048]: ~4.72 MB raw -> estimatedStageMillis == 4 ms (> 2 ms!)
        let tokens = (0..<2_049).map { ($0 * 19 + 3) % 50_000 }
        let scope = "tenant-tight-stage-ms"
        let kinds = [
            CBv2LayerKind(attention: .slidingWindow(1_024), headDim: 256, kvHeads: 2, queryHeads: 4, modelLayerIndex: 0),
            CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 1, queryHeads: 2, modelLayerIndex: 1),
        ]
        let layers = try CBv2CheckpointAttentionLayer.resolve(layerKinds: kinds, dtypes: [.bfloat16, .bfloat16])

        func makeManifest(_ position: Int) throws -> CBv2CompleteCheckpointManifest {
            let windowLen = min(1_024, position)
            return CBv2CompleteCheckpointManifest(
                identity: Self.identity, position: position, chunkSize: 1_024,
                prefixTokens: Array(tokens.prefix(position)), cacheSalt: scope,
                assistantCodecID: nil,
                tensors: [
                    try .init(role: .keys, layer: 0, shape: [1, 2, windowLen, 256], dtype: .bfloat16),
                    try .init(role: .values, layer: 0, shape: [1, 2, windowLen, 256], dtype: .bfloat16),
                    try .init(role: .keys, layer: 1, shape: [1, 1, position, 64], dtype: .bfloat16),
                    try .init(role: .values, layer: 1, shape: [1, 1, position, 64], dtype: .bfloat16),
                ],
                backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout,
                attentionLayers: layers)
        }

        func makeCPUExport(_ manifest: CBv2CompleteCheckpointManifest) -> CBv2CompleteCheckpointExport {
            Device.withDefaultDevice(.cpu) {
                let arrays = manifest.tensors.enumerated().map { idx, desc in
                    MLXArray.zeros(desc.shape, dtype: desc.dtype.mlxDType) + MLXArray(Float(idx + 1)).asType(desc.dtype.mlxDType)
                }
                eval(arrays)
                return CBv2CompleteCheckpointExport(manifest: manifest, arrays: arrays, usesProcessMemoryOwner: false)
            }
        }

        func donate(_ store: SSDHybridCheckpointStore, _ export: CBv2CompleteCheckpointExport, requestID: CBv2RequestID) async -> [Int] {
            await withCheckedContinuation { continuation in
                store.donate(export, requestID: requestID, tokens: tokens, cacheSalt: scope) { continuation.resume(returning: $0) }
            }
        }

        func runTwoTurns(maxStageMillis: Int) async throws -> (
            deltaFilesWritten: Int,
            filesWritten: Int,
            turn2ChainFiles: Int,
            turn2ChainBytes: Int,
            turn2ReadyTokens: [Int],
            turn3CandidatePositions: [Int]
        ) {
            let root = try SSDTestDirectory.parent()
                .appendingPathComponent("delta-tight-ms-\(UUID().uuidString)", isDirectory: true)
            let modelRoot = root.appendingPathComponent("0123456789ab", isDirectory: true)
            try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
            defer { try? FileManager.default.removeItem(at: root) }

            let key = SymmetricKey(size: .bits256)
            let store = SSDHybridCheckpointStore(
                config: .init(
                    modelId: "fixture-tight-ms", identity: Self.identity,
                    backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout,
                    root: modelRoot, dedicatedRoot: root, epochStore: nil,
                    maxReadBytes: 32 << 20, maxStageMillis: maxStageMillis,
                    minEffectiveTokens: 1_024, ttlSeconds: 3_600, strictFsync: false,
                    nowSeconds: { 1_000 }, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
                    incrementalCheckpoints: true, parallelStage: true),
                kekKey: key, kvBudget: nil, diskBudget: SSDDiskBudget(), maxWriteBytesPerDay: 1 << 30)

            let m1024 = try makeManifest(1_024)
            let m2048 = try makeManifest(2_048)

            // Turn 1: cold donation at 1,024.
            let p1 = await donate(store, makeCPUExport(m1024), requestID: .init(1))
            #expect(p1 == [1_024])
            let hashes = store.hashes(tokens: tokens, scope: scope)
            let fullTag1024 = store.lookupKeys.checkpointTag(chainHash: hashes[1_024 / 256 - 1], cacheSalt: scope)
            let tag1024 = Data(fullTag1024.prefix(16))
            let header1024 = try SSDBlockStore.readHeaderOnly(from: store.fileURL(tag1024))
            let parent1024 = SSDHybridCheckpointEnvelope.Parent(
                tag16: tag1024, manifest: m1024,
                commitment: store.lookupKeys.checkpointParentCommitmentHex(
                    parentTag: fullTag1024, parentFileIV: header1024.fileIV))

            // Turn 2: consumed restore of 1,024 followed by donation at 2,048.
            let req2 = CBv2RequestID(2)
            let ready = ReadyPublications()
            store.registerReadyReceipt(requestID: req2, promptTokens: tokens, cacheScope: scope) { ready.append($0) }
            store.lock.withLock {
                store.restoredCheckpoints[req2] = (files: [parent1024], consumed: true)
            }
            let p2 = await donate(store, makeCPUExport(m2048), requestID: req2)
            #expect(p2 == [2_048])
            store.publishReady(requestID: req2, positions: p2)

            let fullTag2048 = store.lookupKeys.checkpointTag(chainHash: hashes[2_048 / 256 - 1], cacheSalt: scope)
            let tag2048 = Data(fullTag2048.prefix(16))
            let chain2048 = try #require(store.index.chain(tag16: tag2048, now: 1_000, ttlSeconds: 3_600))

            // Turn 3: verify `candidate()` admits 2,048 (makeImportPlan receives authenticated manifest 2048
            // and throws a sentinel error so zero GPU/Metal allocation occurs).
            let observed = ObservedPositions()
            var req3 = CBv2Request(id: .init(3), promptTokens: tokens, maxTokens: 8)
            req3.cacheSalt = scope
            _ = await store.stage(
                requestID: .init(3), request: req3,
                reserveReadScratch: { .init(reservation: .init(onRelease: {}), usesProcessMemoryOwner: false) },
                makeImportPlan: { manifest in
                    observed.append(manifest.position)
                    throw CBv2CompleteCheckpointError.incompleteTransfer
                })

            let stats = store.stats()
            await store.closeAndWait()
            return (
                stats.deltaFilesWritten, stats.filesWritten,
                chain2048.tags.count, chain2048.bytes,
                ready.snapshot.map(\.readyTokens),
                observed.snapshot
            )
        }

        // Tight maxStageMillis = 2 ms: delta chain (~3.87 MB -> 3 ms) would fail candidate();
        // deltaEnvelope falls back to standalone (~2.10 MB -> 2 ms), so Turn 2 is both advertised and stageable.
        let tight = try await runTwoTurns(maxStageMillis: 2)
        #expect(tight.deltaFilesWritten == 0)
        #expect(tight.filesWritten == 2)
        #expect(tight.turn2ChainFiles == 1)
        #expect(SSDPrefixCachePolicy.estimatedStageMillis(bytes: tight.turn2ChainBytes) <= 2)
        #expect(tight.turn2ReadyTokens == [2_048])
        #expect(tight.turn3CandidatePositions == [2_048])

        // Generous maxStageMillis = 10 ms: same Turn 2 writes a 2-file delta chain cleanly.
        let generous = try await runTwoTurns(maxStageMillis: 10)
        #expect(generous.deltaFilesWritten == 1)
        #expect(generous.filesWritten == 2)
        #expect(generous.turn2ChainFiles == 2)
        #expect(SSDPrefixCachePolicy.estimatedStageMillis(bytes: generous.turn2ChainBytes) == 4)
        #expect(generous.turn2ReadyTokens == [2_048])
        #expect(generous.turn3CandidatePositions == [2_048])

        // Direct publishReady cap check: an indexed chain exceeding maxStageMillis is never advertised as READY.
        let root = try SSDTestDirectory.parent()
            .appendingPathComponent("publish-ready-cap-\(UUID().uuidString)", isDirectory: true)
        let modelRoot = root.appendingPathComponent("0123456789ab", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SSDHybridCheckpointStore(
            config: .init(
                modelId: "fixture-ready-cap", identity: Self.identity,
                backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout,
                root: modelRoot, dedicatedRoot: root, epochStore: nil,
                maxReadBytes: 32 << 20, maxStageMillis: 2,
                minEffectiveTokens: 1_024, ttlSeconds: 3_600, strictFsync: false,
                nowSeconds: { 1_000 }, diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {},
                incrementalCheckpoints: true),
            kekKey: SymmetricKey(size: .bits256), kvBudget: nil, diskBudget: SSDDiskBudget(),
            maxWriteBytesPerDay: 1 << 30)
        let hashes = store.hashes(tokens: tokens, scope: scope)
        let tag1024 = Data(store.lookupKeys.checkpointTag(chainHash: hashes[1_024 / 256 - 1], cacheSalt: scope).prefix(16))
        let tag2048 = Data(store.lookupKeys.checkpointTag(chainHash: hashes[2_048 / 256 - 1], cacheSalt: scope).prefix(16))
        try FileManager.default.createDirectory(
            at: store.fileURL(tag2048).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: store.fileURL(tag2048))
        // Chain sum = 4 MB -> estimatedStageMillis == 3 > maxStageMillis (2).
        store.index.insert(tag16: tag1024, fileBytes: 2_000_000, lastAccess: 1_000, parent: nil)
        store.index.insert(tag16: tag2048, fileBytes: 2_000_000, lastAccess: 1_000, parent: tag1024)
        let ready = ReadyPublications()
        store.registerReadyReceipt(requestID: .init(9), promptTokens: tokens, cacheScope: scope) { ready.append($0) }
        store.publishReady(requestID: .init(9), positions: [2_048])
        #expect(ready.snapshot.isEmpty, "over-cap chains that candidate() would skip must not be advertised as READY")
        await store.closeAndWait()
    }
}
