// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// A complete checkpoint at D stored against a parent at P < D. Native recurrent
/// layouts (including Qwen4 QSA index keys/positions) and native historical
/// attention layouts export restored prefix rows unchanged, so append-only
/// token-axis tensors keep only the rows the parent lacks; sliding windows,
/// pooled index keys, and fixed-shape recurrent/frontier tensors are stored
/// whole in the leaf while ancestor copies are skipped unread.
struct SSDCheckpointDeltaLayout {
    /// Per block of the leading dimensions, rows `start..<start + stored`.
    struct Rows: Equatable { let blocks: Int, start: Int, stored: Int, rowBytes: Int }
    struct Tensor {
        let byteCount: Int
        let rows: Rows?
        var storedBytes: Int { rows.map { $0.blocks * $0.stored * $0.rowBytes } ?? byteCount }
    }

    /// A restore opens every file of a chain and holds one chunk of each.
    static let maximumChainFiles = 8
    let tensors: [Tensor]

    private static let supportedLayouts: Set<String> = [
        CBv2CompleteCheckpointManifest.pagedLayout,
        CBv2CompleteCheckpointManifest.layout,
        CBv2CompleteCheckpointManifest.historicalAttentionLayout,
    ]

    init?(parent: CBv2CompleteCheckpointManifest, child: CBv2CompleteCheckpointManifest) {
        guard Self.supportedLayouts.contains(child.backendLayout),
            parent.backendLayout == child.backendLayout, parent.identity == child.identity,
            parent.cacheSalt == child.cacheSalt, parent.assistantCodecID == child.assistantCodecID,
            parent.mediaIdentity == nil, child.mediaIdentity == nil, parent.position > 0,
            parent.position < child.position, parent.prefixTokens.count == parent.position,
            child.prefixTokens.starts(with: parent.prefixTokens), parent.tensors.count == child.tensors.count
        else { return nil }
        let isHistorical = child.backendLayout == CBv2CompleteCheckpointManifest.historicalAttentionLayout
        var attentionByModelLayer: [Int: CBv2CheckpointAttentionLayer] = [:]
        if isHistorical {
            guard let attentionLayers = child.attentionLayers,
                parent.attentionLayers == attentionLayers
            else { return nil }
            for (index, layer) in attentionLayers.enumerated() where layer.owner == index {
                attentionByModelLayer[layer.modelLayer] = layer
            }
        }
        var tensors: [Tensor] = []
        for (old, new) in zip(parent.tensors, child.tensors) {
            guard old.role == new.role, old.layer == new.layer, old.dtype == new.dtype,
                old.shape.count == new.shape.count else { return nil }
            let deltaSpec: (axis: Int, offset: Int)?
            if isHistorical {
                guard [.keys, .values].contains(new.role), new.shape.count == 4,
                    let layerID = new.layer, let layer = attentionByModelLayer[layerID]
                else { return nil }
                if let window = layer.window {
                    // Sliding windows shift as the prompt advances: keep the leaf's copy whole.
                    guard old.shape[2] == min(window, parent.position),
                        new.shape[2] == min(window, child.position),
                        old.shape[0] == new.shape[0], old.shape[1] == new.shape[1],
                        old.shape[3] == new.shape[3]
                    else { return nil }
                    deltaSpec = nil
                } else {
                    deltaSpec = (axis: 2, offset: 0)
                }
            } else {
                switch new.role {
                case .keys, .values:
                    guard new.shape.count == 4 else { return nil }
                    deltaSpec = (axis: 2, offset: 0)
                case .assistantHidden, .assistantTokens:
                    guard new.shape.count >= 2 else { return nil }
                    // V2 stores shifted pairs in a moving window. Replace the
                    // entire window from the first delta, even before it fills.
                    if let codec = child.assistantCodecID, codec.hasPrefix("qwen4-hc-residual-tail-v2:"),
                        !codec.hasSuffix(":all") {
                        guard let raw = codec.split(separator: ":").last, let limit = Int(raw), limit > 0,
                            old.shape[1] == min(limit, parent.position - 1),
                            new.shape[1] == min(limit, child.position - 1),
                            old.shape.indices.allSatisfy({ $0 == 1 || old.shape[$0] == new.shape[$0] })
                        else { return nil }
                        deltaSpec = nil
                    } else {
                        deltaSpec = (axis: 1, offset: -1)
                    }
                case .indexKeys:
                    // Qwen4 QSA indexer keys: [1, position, headDim], strictly append-only.
                    guard new.shape.count == 3 else { return nil }
                    deltaSpec = (axis: 1, offset: 0)
                case .indexPositions:
                    // Text Qwen4 QSA indexer positions: [1, position], strictly append-only.
                    guard new.shape.count == 2 else { return nil }
                    deltaSpec = (axis: 1, offset: 0)
                case .pooledIndexKeys:
                    // Qwen4 QSA pooled keys: [1, pooledBlocks, headDim]; tiny (1/compressRatio)
                    // and may recompute across turns, so keep the leaf's copy whole.
                    guard new.shape.count == 3, old.shape[0] == 1, new.shape[0] == 1,
                        old.shape[2] == new.shape[2]
                    else { return nil }
                    deltaSpec = nil
                case .convolution, .recurrent, .assistantFrontier:
                    guard old.shape == new.shape else { return nil }
                    deltaSpec = nil
                default:
                    return nil
                }
            }
            guard let (axis, offset) = deltaSpec else {
                tensors.append(Tensor(byteCount: new.byteCount, rows: nil))
                continue
            }
            let blocks = new.shape[..<axis].reduce(1, *)
            guard blocks > 0, old.shape[axis] == parent.position + offset,
                new.shape[axis] == child.position + offset,
                old.shape.indices.allSatisfy({ $0 == axis || old.shape[$0] == new.shape[$0] })
            else { return nil }
            let (rowsCount, overflow) = blocks.multipliedReportingOverflow(by: new.shape[axis])
            guard !overflow, rowsCount > 0, new.byteCount % rowsCount == 0 else { return nil }
            tensors.append(Tensor(byteCount: new.byteCount, rows: Rows(
                blocks: blocks, start: parent.position + offset, stored: child.position - parent.position,
                rowBytes: new.byteCount / rowsCount)))
        }
        self.tensors = tensors
    }

    /// Stored segments in file order, each within one row block.
    func segments(maximumBytes: Int) -> [SSDHybridCheckpointEnvelope.Segment] {
        var result: [SSDHybridCheckpointEnvelope.Segment] = []
        for (index, tensor) in tensors.enumerated() {
            let blockBytes = tensor.rows.map { $0.stored * $0.rowBytes } ?? tensor.byteCount
            for block in 0..<(tensor.rows?.blocks ?? 1) {
                for start in stride(from: 0, to: blockBytes, by: maximumBytes) {
                    result.append(.init(tensor: index, offset: block * blockBytes + start,
                                        bytes: min(maximumBytes, blockBytes - start)))
                }
            }
        }
        return result
    }

    /// Offset in the complete tensor of a stored segment's first byte.
    func completeOffset(of segment: SSDHybridCheckpointEnvelope.Segment) -> Int {
        guard let rows = tensors[segment.tensor].rows else { return segment.offset }
        let blockBytes = rows.stored * rows.rowBytes
        return (segment.offset / blockBytes * (rows.start + rows.stored) + rows.start) * rows.rowBytes
            + segment.offset % blockBytes
    }

    /// Per tensor, the forward reads that rebuild the leaf of `[root] + deltas`:
    /// (file, bytes, take) takes or skips the next stored bytes of one file.
    static func steps(root: CBv2CompleteCheckpointManifest, deltas: [Self]) -> [[(file: Int, bytes: Int, take: Bool)]] {
        guard let leaf = deltas.last else { return root.tensors.map { [(0, $0.byteCount, true)] } }
        return leaf.tensors.indices.map { index in
            guard let rows = leaf.tensors[index].rows else {
                // Only the leaf's copy of a replaced tensor is read.
                let skipped = [root.tensors[index].byteCount] + deltas.dropLast().map { $0.tensors[index].storedBytes }
                return skipped.enumerated().map { ($0.offset, $0.element, false) }
                    + [(deltas.count, leaf.tensors[index].storedBytes, true)]
            }
            // Per row block: the root's leading rows, then each delta's rows.
            let stored = deltas.map { $0.tensors[index].rows?.stored ?? 0 }
            let fileRows = [rows.start + rows.stored - stored.reduce(0, +)] + stored
            return (0..<rows.blocks).flatMap { _ in
                fileRows.enumerated().map { ($0.offset, $0.element * rows.rowBytes, true) }
            }
        }
    }
}
