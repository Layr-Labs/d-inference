import CryptoKit
import Foundation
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
}
