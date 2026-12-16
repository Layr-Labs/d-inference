import Foundation

/// The layer kinds a two-Mac layer pipeline can place on either rank. A stage
/// owns a contiguous range of whole layers; each layer's state stays on the
/// rank that runs it, so only the residual stream and explicit hand-offs cross
/// the cut.
public enum StageLayerKind: String, Codable, Sendable {
    case gatedDeltaNet = "gated_delta_net"
    case sparseAttention = "sparse_attention"
    case slidingAttention = "sliding_attention"
    case fullAttention = "full_attention"
}

/// Model geometry a layer-pipeline placement needs, derived from the
/// registered artifact configuration rather than from tensor sizes at runtime.
///
/// Sources for `qwen4MoE35BA3B`: the published `Qwen4-35B-A3B` text geometry
/// pinned by `Qwen4MoEMediaPolicyTests` (2,048 hidden, 40 layers) and the
/// per-layer synthetic bench `Qwen4A3BSyntheticDecodeBench` (Qwen4-35B-A3B's
/// served per-layer geometry: 16 query heads, 2 KV heads of 256, 32 linear
/// value heads, 16 linear key heads of 128, 256 routed experts of 512 with
/// top-8, shared expert 512, four hyper-connection streams, indexer 4 heads of
/// 128 with compression ratio 4). The sidecar bytes per token mirror
/// `Qwen4ExpPrefillMemory.qsaSidecarBytesPerToken` at the SDK base. Weight
/// bytes are a configuration-derived estimate (affine groups as the synthetic
/// bench quantizes them); they are not an artifact hash or a load quote.
///
/// Sources for `gemma4_26B`: `Gemma4StageGeometry` in the cluster runtime and
/// the registered QAT lattice artifact's text tensor byte count
/// (`docs/reports/2026-11-15-gemma-c-public-pair.md`).
public struct StageModelGeometry: Codable, Equatable, Sendable {
    public enum Family: String, Codable, Sendable {
        case qwen4MoE35BA3B = "qwen4-35b-a3b"
        case gemma4_26B = "gemma4-26b-qat-4bit"
    }

    public let family: Family
    public let hiddenSize: Int
    public let layerCount: Int
    public let layerKinds: [StageLayerKind]
    /// Hyper-connection streams (Qwen4) or one residual stream (Gemma 4).
    public let residualStreams: Int
    public let activationBytes: Int
    public let maximumContextTokens: Int
    public let vocabularySize: Int
    public let mtpHeadLayers: Int
    /// Bytes of one layer's K plus V cache added per context token, zero for a
    /// layer whose cache is a fixed recurrent state.
    public let layerKVBytesPerToken: [Int]
    /// Token window capping a layer's KV cache; nil means the whole context.
    public let layerKVWindow: [Int?]
    /// Fixed per-request state bytes of one layer (the GDN convolution and SSM
    /// state), zero for attention layers.
    public let layerFixedStateBytes: [Int]
    /// Estimated stored weight bytes of one layer (see the type comment).
    public let layerWeightBytes: [Int]
    /// Weights the first rank holds before its first layer (embedding table).
    public let leadingWeightBytes: Int
    /// Weights the last rank holds after its last layer (output head and any
    /// speculative head).
    public let trailingWeightBytes: Int

    /// Bytes per token of the activation hand-off that crosses the layer cut:
    /// every residual stream of the current token.
    public var boundaryBytesPerToken: Int {
        residualStreams * hiddenSize * activationBytes
    }

    public var totalWeightBytes: Int {
        leadingWeightBytes + layerWeightBytes.reduce(0, +) + trailingWeightBytes
    }

    public var totalFixedStateBytes: Int {
        layerFixedStateBytes.reduce(0, +)
    }

    public init(family: Family, hiddenSize: Int, layerKinds: [StageLayerKind], residualStreams: Int,
                activationBytes: Int, maximumContextTokens: Int, vocabularySize: Int, mtpHeadLayers: Int,
                layerKVBytesPerToken: [Int], layerKVWindow: [Int?], layerFixedStateBytes: [Int],
                layerWeightBytes: [Int], leadingWeightBytes: Int = 0, trailingWeightBytes: Int = 0) throws {
        guard !layerKinds.isEmpty else { throw StageError.invalidGeometry("Geometry needs at least one layer") }
        guard hiddenSize > 0, residualStreams > 0, activationBytes > 0, maximumContextTokens > 0,
              vocabularySize > 0, mtpHeadLayers >= 0 else {
            throw StageError.invalidGeometry("Geometry dimensions and context window must be positive")
        }
        guard layerKVBytesPerToken.count == layerKinds.count, layerKVWindow.count == layerKinds.count,
              layerFixedStateBytes.count == layerKinds.count, layerWeightBytes.count == layerKinds.count else {
            throw StageError.invalidGeometry("Every per-layer array must have one entry per layer")
        }
        guard layerKVBytesPerToken.allSatisfy({ $0 >= 0 }), layerFixedStateBytes.allSatisfy({ $0 >= 0 }),
              layerWeightBytes.allSatisfy({ $0 >= 0 }), leadingWeightBytes >= 0, trailingWeightBytes >= 0,
              layerKVWindow.allSatisfy({ $0.map { $0 > 0 } ?? true }) else {
            throw StageError.invalidGeometry("Per-layer byte and window values must be non-negative")
        }
        self.family = family
        self.hiddenSize = hiddenSize
        self.layerCount = layerKinds.count
        self.layerKinds = layerKinds
        self.residualStreams = residualStreams
        self.activationBytes = activationBytes
        self.maximumContextTokens = maximumContextTokens
        self.vocabularySize = vocabularySize
        self.mtpHeadLayers = mtpHeadLayers
        self.layerKVBytesPerToken = layerKVBytesPerToken
        self.layerKVWindow = layerKVWindow
        self.layerFixedStateBytes = layerFixedStateBytes
        self.layerWeightBytes = layerWeightBytes
        self.leadingWeightBytes = leadingWeightBytes
        self.trailingWeightBytes = trailingWeightBytes
    }

    /// KV bytes this layer holds at `contextTokens` of one request.
    public func layerKVBytes(layer: Int, contextTokens: Int) -> Int {
        guard layerKinds.indices.contains(layer), layerKVWindow.indices.contains(layer),
              layerKVBytesPerToken.indices.contains(layer), contextTokens > 0 else { return 0 }
        let tokens = layerKVWindow[layer].map { min(contextTokens, $0) } ?? contextTokens
        return layerKVBytesPerToken[layer] * tokens
    }

    /// State this layer holds at `contextTokens` of one request.
    public func layerStateBytes(layer: Int, contextTokens: Int) -> Int {
        let fixed = layerFixedStateBytes.indices.contains(layer) ? layerFixedStateBytes[layer] : 0
        return fixed + layerKVBytes(layer: layer, contextTokens: contextTokens)
    }

    /// State the layers in `range` hold at `contextTokens` of one request.
    public func stateBytes(layers range: Range<Int>, contextTokens: Int) -> Int {
        guard !range.isEmpty else { return 0 }
        return range.clamp(to: 0..<layerCount).reduce(0) { $0 + layerStateBytes(layer: $1, contextTokens: contextTokens) }
    }

    /// Weight bytes the layers in `range` hold, plus the leading or trailing
    /// artifact weights owned by the first or last rank.
    public func weightBytes(layers range: Range<Int>, rank: Int, ranks: Int) -> Int {
        let clamped = range.clamp(to: 0..<min(layerCount, layerWeightBytes.count))
        var bytes = clamped.reduce(0) { $0 + layerWeightBytes[$1] }
        if rank == 0 { bytes += leadingWeightBytes }
        if rank == ranks - 1 { bytes += trailingWeightBytes }
        return bytes
    }

    /// Largest context a rank holding `layers` can keep in `availableBytes`
    /// after its weights and `workspaceBytes`, capped by the declared window.
    public func maximumContextTokens(layers range: Range<Int>, rank: Int, ranks: Int,
                                     availableBytes: Int, workspaceBytes: Int) -> Int {
        let weights = weightBytes(layers: range, rank: rank, ranks: ranks)
        let roomForKV = availableBytes - weights - workspaceBytes
        guard roomForKV > 0 else { return 0 }
        let clamped = range.clamp(to: 0..<layerCount)
        let fixed = clamped.reduce(0) { $0 + (layerFixedStateBytes.indices.contains($1) ? layerFixedStateBytes[$1] : 0) }
        guard fixed <= roomForKV else { return 0 }
        func fits(_ context: Int) -> Bool {
            stateBytes(layers: clamped, contextTokens: context) <= roomForKV
        }
        if fits(maximumContextTokens) { return maximumContextTokens }
        var low = 0, high = maximumContextTokens
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(middle) { low = middle } else { high = middle - 1 }
        }
        return low
    }
}

extension StageModelGeometry {
    /// Qwen4-35B-A3B (`qwen4_moe` / `qwen4_moe_text`) served per-layer geometry.
    public static let qwen4MoE35BA3B: StageModelGeometry = {
        let hidden = 2048
        let layers = 40
        let residualStreams = 4
        let activationBytes = 2
        let kvHeads = 2
        let headDim = 256
        let indexerSidecar = indexerSize(indexerHeadDim: 128, compressRatio: 4, dtypeSize: 2)
        let qsaKVPerToken = kvHeads * headDim * 2 * 2 + indexerSidecar
        let gdnState = gatedDeltaState(
            keyHeads: 16, keyHeadDim: 128, valueHeads: 32, valueHeadDim: 128,
            convKernelDim: 4, convolutionBytes: 2, recurrentBytes: 4)
        var kinds: [StageLayerKind] = []
        for index in 0..<layers {
            kinds.append((index + 1) % 4 == 0 ? .sparseAttention : .gatedDeltaNet)
        }
        let gdnWeights = denseBytes(weights: 25_165_824, bits: 8, groupSize: 64)
            + denseBytes(weights: 4_300_000, bits: 8, groupSize: 64)
        let sparseWeights = denseBytes(weights: 8_388_608 + 1_048_576 + 8_388_608 + 2_000_000 + 4_300_000,
                                       bits: 8, groupSize: 64)
        let routedExpertWeights = denseBytes(weights: 256 * 3 * 512 * 2048, bits: 4, groupSize: 64)
        let sharedExpertWeights = denseBytes(weights: 3 * 512 * 2048, bits: 8, groupSize: 128)
        let routerWeights = 256 * 2048 * 2
        let layerWeights = kinds.map { kind in
            (kind == .sparseAttention ? sparseWeights : gdnWeights)
                + routedExpertWeights + sharedExpertWeights + routerWeights
        }
        let embedding = 248_320 * hidden * 2
        let head = denseBytes(weights: 248_320 * hidden, bits: 6, groupSize: 64)
        let mtpHead = gdnWeights + routedExpertWeights + sharedExpertWeights + routerWeights
        return try! StageModelGeometry(
            family: .qwen4MoE35BA3B, hiddenSize: hidden, layerKinds: kinds, residualStreams: residualStreams,
            activationBytes: activationBytes, maximumContextTokens: 1_048_576, vocabularySize: 248_320,
            mtpHeadLayers: 1,
            layerKVBytesPerToken: kinds.map { $0 == .sparseAttention ? qsaKVPerToken : 0 },
            layerKVWindow: kinds.map { _ in nil },
            layerFixedStateBytes: kinds.map { $0 == .gatedDeltaNet ? gdnState : 0 },
            layerWeightBytes: layerWeights, leadingWeightBytes: embedding,
            trailingWeightBytes: head + mtpHead)
    }()

    /// Gemma 4 26B QAT lattice registered geometry.
    public static let gemma4_26B: StageModelGeometry = {
        let hidden = 2816
        let layers = 30
        let kinds: [StageLayerKind] = (0..<layers).map { (($0 + 1) % 6 == 0) ? .fullAttention : .slidingAttention }
        let slidingKV = 8 * 256 * 2 * 2
        let fullKV = 2 * 512 * 2 * 2
        let totalTextBytes = 16_819_251_260
        let perLayer = totalTextBytes / layers
        var weights = Array(repeating: perLayer, count: layers)
        weights[0] += totalTextBytes - perLayer * layers
        return try! StageModelGeometry(
            family: .gemma4_26B, hiddenSize: hidden, layerKinds: kinds, residualStreams: 1,
            activationBytes: 2, maximumContextTokens: 262_144, vocabularySize: 262_144, mtpHeadLayers: 0,
            layerKVBytesPerToken: kinds.map { $0 == .fullAttention ? fullKV : slidingKV },
            layerKVWindow: kinds.map { $0 == .slidingAttention ? 1024 : nil },
            layerFixedStateBytes: kinds.map { _ in 0 },
            layerWeightBytes: weights)
    }()

    static func indexerSize(indexerHeadDim: Int, compressRatio: Int, dtypeSize: Int) -> Int {
        let raw = indexerHeadDim * dtypeSize
        let pooled = (raw + max(1, compressRatio) - 1) / max(1, compressRatio)
        return raw + pooled + 24
    }

    static func gatedDeltaState(keyHeads: Int, keyHeadDim: Int, valueHeads: Int, valueHeadDim: Int,
                                convKernelDim: Int, convolutionBytes: Int, recurrentBytes: Int) -> Int {
        let keyDim = keyHeads * keyHeadDim
        let valueDim = valueHeads * valueHeadDim
        let convDim = 2 * keyDim + valueDim
        let conv = max(0, convKernelDim - 1) * convDim * convolutionBytes
        let recurrent = valueHeads * valueHeadDim * keyHeadDim * recurrentBytes
        return conv + recurrent
    }

    /// Stored bytes of an affine-quantized matrix: `bits` a weight plus two
    /// 16-bit parameters per group of `groupSize` weights.
    static func denseBytes(weights: Int, bits: Int, groupSize: Int) -> Int {
        guard weights > 0, groupSize > 0 else { return 0 }
        let groups = (weights + groupSize - 1) / groupSize
        return (weights * bits + 7) / 8 + groups * 4
    }
}

public struct StageRankQuote: Equatable, Sendable {
    public let rank: Int
    public let layers: Range<Int>
    public let weightBytes: Int
    public let stateBytes: Int
    public let totalBytes: Int
}

public struct StageSplitQuote: Equatable, Sendable {
    public let cut: Int
    public let contextTokens: Int
    public let ranks: [StageRankQuote]
}

extension StageModelGeometry {
    /// The split at `cut`: rank 0 runs layers `0..<cut`, rank 1 the rest.
    /// A cut outside `1..<layerCount` is refused.
    public func quote(cut: Int, contextTokens: Int) throws -> StageSplitQuote {
        guard (1..<layerCount).contains(cut) else { throw StageError.invalidCut(cut: cut, layerCount: layerCount) }
        let ranges = [0..<cut, cut..<layerCount]
        let ranks = ranges.enumerated().map { rank, range in
            let weights = weightBytes(layers: range, rank: rank, ranks: 2)
            let state = stateBytes(layers: range, contextTokens: contextTokens)
            return StageRankQuote(rank: rank, layers: range, weightBytes: weights, stateBytes: state,
                                  totalBytes: weights + state)
        }
        return StageSplitQuote(cut: cut, contextTokens: contextTokens, ranks: ranks)
    }

    /// The cut in `1..<layerCount` whose heavier rank quotes the least bytes at
    /// `contextTokens`; ties keep the smaller weight/state imbalance, then the
    /// smaller cut. `nil` when no cut exists.
    public func balancedCut(contextTokens: Int) -> Int? {
        guard layerCount >= 2 else { return nil }
        var best: (cut: Int, total: Int, imbalance: Int)?
        for cut in 1..<layerCount {
            guard let quote = try? quote(cut: cut, contextTokens: contextTokens) else { continue }
            let a = quote.ranks[0].totalBytes, b = quote.ranks[1].totalBytes
            let candidate = (cut, max(a, b), abs(a - b))
            if let current = best {
                if candidate.1 < current.total || (candidate.1 == current.total && candidate.2 < current.imbalance) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best?.cut
    }
}

public enum StageError: Error, Equatable, CustomStringConvertible {
    case invalidCut(cut: Int, layerCount: Int)
    case invalidGeometry(String)
    case handoff(String)
    case scheduler(String)
    case fallback(String)

    public var description: String {
        switch self {
        case let .invalidCut(cut, layerCount): "Cut \(cut) is outside 1..<\(layerCount)"
        case let .invalidGeometry(reason): "Geometry refused: \(reason)"
        case let .handoff(reason): "Hand-off refused: \(reason)"
        case let .scheduler(reason): "Schedule refused: \(reason)"
        case let .fallback(reason): "Fallback refused: \(reason)"
        }
    }
}

extension Range where Bound == Int {
    func clamp(to range: Range<Int>) -> Range<Int> {
        let lower = Swift.max(self.lowerBound, range.lowerBound)
        let upper = Swift.min(self.upperBound, range.upperBound)
        return lower < upper ? lower..<upper : range.lowerBound..<range.lowerBound
    }
}

extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
