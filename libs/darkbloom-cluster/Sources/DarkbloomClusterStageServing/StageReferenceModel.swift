import Foundation

/// Tiny deterministic Qwen4-like model geometry for the stage-split exactness
/// oracle: hyper-connection residual streams, GDN recurrent mixer layers and
/// causal attention mixer layers, routed MoE plus a shared expert on every
/// layer. It is not a Qwen4 kernel implementation; it executes the same
/// per-layer arithmetic on either side of a cut so activation and KV hand-offs
/// can be checked bit for bit without a GPU.
public struct StageReferenceConfig: Equatable, Sendable {
    public var hidden = 8
    public var layers = 8
    public var fullAttentionInterval = 4
    public var residualStreams = 4
    public var queryHeads = 2
    public var kvHeads = 1
    public var headDim = 4
    public var gdnKeyHeads = 1
    public var gdnValueHeads = 2
    public var gdnKeyDim = 4
    public var gdnValueDim = 4
    public var gdnConvKernel = 3
    public var routedExperts = 4
    public var expertsPerToken = 2
    public var moeIntermediate = 6
    public var sharedIntermediate = 6
    public var vocabulary = 32
    public var seed: UInt64 = 0x9E37_79B9_7F4A_7C15

    public init() {}

    public var layerKinds: [StageLayerKind] {
        (0..<layers).map { ($0 + 1) % fullAttentionInterval == 0 ? .sparseAttention : .gatedDeltaNet }
    }
}

struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func float() -> Float {
        let value = Int(next() >> 40) % 2001 - 1000
        return Float(value) / 5120
    }
}

struct StageReferenceLayerWeights {
    let kind: StageLayerKind
    let wq: [Float]
    let wk: [Float]
    let wv: [Float]
    let wo: [Float]
    let conv: [Float]
    let beta: [Float]
    let decay: [Float]
    let router: [Float]
    let expertGate: [[Float]]
    let expertUp: [[Float]]
    let expertDown: [[Float]]
    let sharedGate: [Float]
    let sharedUp: [Float]
    let sharedDown: [Float]
    let streamScale: [Float]
    let hcMix: [Float]
}

struct StageReferenceWeights {
    let config: StageReferenceConfig
    let embedding: [Float]
    let layers: [StageReferenceLayerWeights]
    let head: [Float]

    init(_ config: StageReferenceConfig) {
        self.config = config
        var generator = SplitMix64(state: config.seed)
        let h = config.hidden
        let s = config.residualStreams
        embedding = Self.matrix(&generator, rows: config.vocabulary, columns: h)
        head = Self.matrix(&generator, rows: config.vocabulary, columns: h)
        let kinds = config.layerKinds
        let qDim = config.queryHeads * config.headDim
        let kvDim = config.kvHeads * config.headDim
        let kDim = config.gdnKeyHeads * config.gdnKeyDim
        let vDim = config.gdnValueHeads * config.gdnValueDim
        let convDim = 2 * kDim + vDim
        layers = kinds.map { kind in
            let wqRows = kind == .sparseAttention ? qDim : kDim
            let wkRows = kind == .sparseAttention ? kvDim : kDim
            let wvRows = kind == .sparseAttention ? kvDim : vDim
            let woCols = kind == .sparseAttention ? qDim : vDim
            return StageReferenceLayerWeights(
                kind: kind,
                wq: Self.matrix(&generator, rows: wqRows, columns: h),
                wk: Self.matrix(&generator, rows: wkRows, columns: h),
                wv: Self.matrix(&generator, rows: wvRows, columns: h),
                wo: Self.matrix(&generator, rows: h, columns: woCols),
                conv: Self.matrix(&generator, rows: convDim, columns: config.gdnConvKernel),
                beta: Self.matrix(&generator, rows: config.gdnValueHeads, columns: h),
                decay: Self.matrix(&generator, rows: config.gdnValueHeads, columns: h),
                router: Self.matrix(&generator, rows: config.routedExperts, columns: h),
                expertGate: (0..<config.routedExperts).map { _ in
                    Self.matrix(&generator, rows: config.moeIntermediate, columns: h)
                },
                expertUp: (0..<config.routedExperts).map { _ in
                    Self.matrix(&generator, rows: config.moeIntermediate, columns: h)
                },
                expertDown: (0..<config.routedExperts).map { _ in
                    Self.matrix(&generator, rows: h, columns: config.moeIntermediate)
                },
                sharedGate: Self.matrix(&generator, rows: config.sharedIntermediate, columns: h),
                sharedUp: Self.matrix(&generator, rows: config.sharedIntermediate, columns: h),
                sharedDown: Self.matrix(&generator, rows: h, columns: config.sharedIntermediate),
                streamScale: (0..<s).map { _ in 0.5 + 0.5 * abs(generator.float()) },
                hcMix: Self.matrix(&generator, rows: s, columns: s))
        }
    }

    static func matrix(_ generator: inout SplitMix64, rows: Int, columns: Int) -> [Float] {
        var values: [Float] = []
        values.reserveCapacity(rows * columns)
        for _ in 0..<(rows * columns) { values.append(generator.float()) }
        return values
    }

    static func linear(_ weights: [Float], rows: Int, columns: Int, _ x: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: rows)
        for row in 0..<rows {
            let base = row * columns
            var sum: Float = 0
            for column in 0..<columns { sum += weights[base + column] * x[column] }
            out[row] = sum
        }
        return out
    }

    static func rmsNorm(_ x: [Float]) -> [Float] {
        var sum: Float = 0
        for value in x { sum += value * value }
        let mean = sum / Float(x.count)
        let inverse = 1 / (mean + 1e-5).squareRoot()
        var out = [Float](repeating: 0, count: x.count)
        for index in x.indices { out[index] = x[index] * inverse }
        return out
    }

    static func silu(_ x: Float) -> Float {
        x / (1 + Float(exp(-Double(x))))
    }

    static func sigmoid(_ x: Float) -> Float {
        1 / (1 + Float(exp(-Double(x))))
    }

    func embed(_ token: Int) -> [[Float]] {
        var streams: [[Float]] = []
        let h = config.hidden
        let base = token * h
        for stream in 0..<config.residualStreams {
            let scale = 1 / Float(stream + 1)
            var row = [Float](repeating: 0, count: h)
            for index in 0..<h { row[index] = embedding[base + index] * scale }
            streams.append(row)
        }
        return streams
    }

    func logits(_ streams: [[Float]]) -> [Float] {
        let h = config.hidden
        let s = config.residualStreams
        var mean = [Float](repeating: 0, count: h)
        for index in 0..<h {
            var sum: Float = 0
            for stream in 0..<s { sum += streams[stream][index] }
            mean[index] = sum / Float(s)
        }
        let normed = Self.rmsNorm(mean)
        return Self.linear(head, rows: config.vocabulary, columns: h, normed)
    }

    func greedy(_ logits: [Float]) -> Int {
        var bestIndex = 0
        var bestValue = logits[0]
        for index in 1..<logits.count where logits[index] > bestValue {
            bestIndex = index
            bestValue = logits[index]
        }
        return bestIndex
    }
}

final class StageReferenceLayerExecutor {
    let index: Int
    let weights: StageReferenceLayerWeights
    let config: StageReferenceConfig
    private var convHistory: [Float]
    private var recurrent: [Float]
    private var keys: [Float] = []
    private var values: [Float] = []
    private var tokenCount = 0

    init(index: Int, weights: StageReferenceLayerWeights, config: StageReferenceConfig) {
        self.index = index
        self.weights = weights
        self.config = config
        let kDim = config.gdnKeyHeads * config.gdnKeyDim
        let vDim = config.gdnValueHeads * config.gdnValueDim
        let convDim = 2 * kDim + vDim
        convHistory = [Float](repeating: 0, count: convDim * max(0, config.gdnConvKernel - 1))
        recurrent = [Float](repeating: 0, count: config.gdnValueHeads * config.gdnValueDim * config.gdnKeyDim)
    }

    var kvBytes: Int {
        (keys.count + values.count) * MemoryLayout<Float>.size
    }

    func forward(_ input: [[Float]]) -> [[Float]] {
        let config = self.config
        let h = config.hidden
        let streams = config.residualStreams
        var mean = [Float](repeating: 0, count: h)
        for index in 0..<h {
            var sum: Float = 0
            for stream in 0..<streams { sum += input[stream][index] }
            mean[index] = sum / Float(streams)
        }
        let normed = StageReferenceWeights.rmsNorm(mean)
        let mixer = mixerOutput(normed)
        let mlp = moeOutput(normed)
        var branch = [Float](repeating: 0, count: h)
        for index in 0..<h { branch[index] = mixer[index] + mlp[index] }
        var updated: [[Float]] = []
        updated.reserveCapacity(streams)
        for stream in 0..<streams {
            var row = [Float](repeating: 0, count: h)
            for index in 0..<h { row[index] = input[stream][index] + branch[index] * weights.streamScale[stream] }
            updated.append(row)
        }
        var mixed: [[Float]] = []
        for stream in 0..<streams {
            var row = [Float](repeating: 0, count: h)
            for other in 0..<streams {
                let coefficient = weights.hcMix[stream * streams + other]
                for index in 0..<h { row[index] += coefficient * updated[other][index] }
            }
            mixed.append(row)
        }
        return mixed
    }

    private func mixerOutput(_ normed: [Float]) -> [Float] {
        let config = self.config
        let h = config.hidden
        if weights.kind == .sparseAttention {
            let qDim = config.queryHeads * config.headDim
            let kvDim = config.kvHeads * config.headDim
            let q = StageReferenceWeights.linear(weights.wq, rows: qDim, columns: h, normed)
            let k = StageReferenceWeights.linear(weights.wk, rows: kvDim, columns: h, normed)
            let v = StageReferenceWeights.linear(weights.wv, rows: kvDim, columns: h, normed)
            keys.append(contentsOf: k)
            values.append(contentsOf: v)
            tokenCount += 1
            let past = tokenCount
            let headDim = config.headDim
            var attended = [Float](repeating: 0, count: qDim)
            let scale = 1 / Float(headDim).squareRoot()
            for head in 0..<config.queryHeads {
                let kvHead = head % config.kvHeads
                var scores = [Float](repeating: 0, count: past)
                var maximum = -Float.greatestFiniteMagnitude
                for token in 0..<past {
                    var dot: Float = 0
                    for dimension in 0..<headDim {
                        dot += q[head * headDim + dimension] * keys[token * kvDim + kvHead * headDim + dimension]
                    }
                    let score = dot * scale
                    scores[token] = score
                    if score > maximum { maximum = score }
                }
                var sum: Float = 0
                for token in 0..<past {
                    let weight = Float(exp(Double(scores[token] - maximum)))
                    scores[token] = weight
                    sum += weight
                }
                for token in 0..<past {
                    let weight = scores[token] / sum
                    for dimension in 0..<headDim {
                        attended[head * headDim + dimension] += weight * values[token * kvDim + kvHead * headDim + dimension]
                    }
                }
            }
            return StageReferenceWeights.linear(weights.wo, rows: h, columns: qDim, attended)
        }
        let kDim = config.gdnKeyHeads * config.gdnKeyDim
        let vDim = config.gdnValueHeads * config.gdnValueDim
        let convDim = 2 * kDim + vDim
        let kernel = config.gdnConvKernel
        let historyLength = max(0, kernel - 1)
        let q = StageReferenceWeights.linear(weights.wq, rows: kDim, columns: h, normed)
        let k = StageReferenceWeights.linear(weights.wk, rows: kDim, columns: h, normed)
        let v = StageReferenceWeights.linear(weights.wv, rows: vDim, columns: h, normed)
        var combined = [Float](repeating: 0, count: convDim)
        for index in 0..<kDim { combined[index] = q[index] }
        for index in 0..<kDim { combined[kDim + index] = k[index] }
        for index in 0..<vDim { combined[2 * kDim + index] = v[index] }
        var convolved = [Float](repeating: 0, count: convDim)
        for dimension in 0..<convDim {
            var sum: Float = 0
            for tap in 0..<historyLength {
                sum += weights.conv[dimension * kernel + tap] * convHistory[dimension * historyLength + tap]
            }
            sum += weights.conv[dimension * kernel + kernel - 1] * combined[dimension]
            convolved[dimension] = sum
            if historyLength > 0 {
                for tap in 0..<(historyLength - 1) {
                    convHistory[dimension * historyLength + tap] = convHistory[dimension * historyLength + tap + 1]
                }
                convHistory[dimension * historyLength + historyLength - 1] = combined[dimension]
            }
        }
        let qConv = Array(convolved[0..<kDim])
        let kConv = Array(convolved[kDim..<(2 * kDim)])
        let vConv = Array(convolved[(2 * kDim)..<convDim])
        let keyDim = config.gdnKeyDim
        let valueDim = config.gdnValueDim
        var raw = [Float](repeating: 0, count: vDim)
        for valueHead in 0..<config.gdnValueHeads {
            let keyHead = valueHead % config.gdnKeyHeads
            let qBase = keyHead * keyDim
            let kBase = keyHead * keyDim
            let vBase = valueHead * valueDim
            let stateBase = valueHead * valueDim * keyDim
            var betaDot: Float = 0
            var decayDot: Float = 0
            for index in 0..<h {
                betaDot += weights.beta[valueHead * h + index] * normed[index]
                decayDot += weights.decay[valueHead * h + index] * normed[index]
            }
            let beta = StageReferenceWeights.sigmoid(betaDot)
            let decay = 0.5 + 0.5 * StageReferenceWeights.sigmoid(decayDot)
            for valueIndex in 0..<valueDim {
                var output: Float = 0
                for keyIndex in 0..<keyDim {
                    let old = recurrent[stateBase + valueIndex * keyDim + keyIndex]
                    let updated = decay * old + beta * vConv[vBase + valueIndex] * kConv[kBase + keyIndex]
                    recurrent[stateBase + valueIndex * keyDim + keyIndex] = updated
                    output += updated * qConv[qBase + keyIndex]
                }
                raw[vBase + valueIndex] = output
            }
        }
        return StageReferenceWeights.linear(weights.wo, rows: h, columns: vDim, raw)
    }

    private func moeOutput(_ normed: [Float]) -> [Float] {
        let config = self.config
        let h = config.hidden
        var logits = [Float](repeating: 0, count: config.routedExperts)
        for expert in 0..<config.routedExperts {
            var sum: Float = 0
            for index in 0..<h { sum += weights.router[expert * h + index] * normed[index] }
            logits[expert] = sum
        }
        var selected: [(index: Int, logit: Float)] = []
        var used = [Bool](repeating: false, count: config.routedExperts)
        for _ in 0..<min(config.expertsPerToken, config.routedExperts) {
            var bestIndex = -1
            var bestValue = -Float.greatestFiniteMagnitude
            for expert in 0..<config.routedExperts where !used[expert] {
                if logits[expert] > bestValue {
                    bestValue = logits[expert]
                    bestIndex = expert
                }
            }
            guard bestIndex >= 0 else { break }
            used[bestIndex] = true
            selected.append((bestIndex, bestValue))
        }
        selected.sort { $0.index < $1.index }
        let maximum = selected.map(\.logit).max() ?? 0
        var denominator: Float = 0
        for entry in selected { denominator += Float(exp(Double(entry.logit - maximum))) }
        var out = [Float](repeating: 0, count: h)
        for entry in selected {
            let weight = Float(exp(Double(entry.logit - maximum))) / max(denominator, 1e-20)
            let expert = expertForward(normed, gate: weights.expertGate[entry.index],
                                       up: weights.expertUp[entry.index], down: weights.expertDown[entry.index],
                                       intermediate: config.moeIntermediate)
            for index in 0..<h { out[index] += weight * expert[index] }
        }
        let shared = expertForward(normed, gate: weights.sharedGate, up: weights.sharedUp,
                                   down: weights.sharedDown, intermediate: config.sharedIntermediate)
        for index in 0..<h { out[index] += shared[index] }
        return out
    }

    private func expertForward(_ x: [Float], gate: [Float], up: [Float], down: [Float], intermediate: Int) -> [Float] {
        let h = config.hidden
        let gateOut = StageReferenceWeights.linear(gate, rows: intermediate, columns: h, x)
        let upOut = StageReferenceWeights.linear(up, rows: intermediate, columns: h, x)
        var activated = [Float](repeating: 0, count: intermediate)
        for index in 0..<intermediate {
            activated[index] = StageReferenceWeights.silu(gateOut[index]) * upOut[index]
        }
        return StageReferenceWeights.linear(down, rows: h, columns: intermediate, activated)
    }

    func encodeState() -> Data {
        var data = Data()
        data.append(kindByte)
        if weights.kind == .sparseAttention {
            data.appendBigEndian(UInt32(tokenCount))
            for value in keys { data.appendBigEndian(value.bitPattern) }
            for value in values { data.appendBigEndian(value.bitPattern) }
        } else {
            for value in convHistory { data.appendBigEndian(value.bitPattern) }
            for value in recurrent { data.appendBigEndian(value.bitPattern) }
        }
        return data
    }

    private var kindByte: UInt8 { weights.kind == .sparseAttention ? 1 : 0 }

    func decodeState(_ data: Data) throws {
        let config = self.config
        let kDim = config.gdnKeyHeads * config.gdnKeyDim
        let vDim = config.gdnValueHeads * config.gdnValueDim
        let convDim = 2 * kDim + vDim
        let historyLength = max(0, config.gdnConvKernel - 1)
        let kvDim = config.kvHeads * config.headDim
        guard let first = data.first, first == kindByte else {
            throw StageError.handoff("Reference layer state kind differs")
        }
        if weights.kind == .sparseAttention {
            guard data.count >= 5 else { throw StageError.handoff("Reference KV state is short") }
            var countCursor = 1
            let count = Int(readBigEndianUInt32(data, cursor: &countCursor))
            guard count >= 0, count <= 1_000_000 else { throw StageError.handoff("Reference KV token count is out of bounds") }
            let expected = 5 + count * kvDim * 2 * 4
            guard data.count == expected else { throw StageError.handoff("Reference KV state length differs") }
            keys = [Float]()
            values = [Float]()
            keys.reserveCapacity(count * kvDim)
            values.reserveCapacity(count * kvDim)
            var cursor = 5
            for _ in 0..<(count * kvDim) {
                keys.append(Float(bitPattern: readBigEndianUInt32(data, cursor: &cursor)))
            }
            for _ in 0..<(count * kvDim) {
                values.append(Float(bitPattern: readBigEndianUInt32(data, cursor: &cursor)))
            }
            tokenCount = count
        } else {
            let expected = 1 + (convDim * historyLength + config.gdnValueHeads * config.gdnValueDim * config.gdnKeyDim) * 4
            guard data.count == expected else { throw StageError.handoff("Reference recurrent state length differs") }
            var cursor = 1
            convHistory = []
            recurrent = []
            convHistory.reserveCapacity(convDim * historyLength)
            recurrent.reserveCapacity(config.gdnValueHeads * config.gdnValueDim * config.gdnKeyDim)
            for _ in 0..<(convDim * historyLength) {
                convHistory.append(Float(bitPattern: readBigEndianUInt32(data, cursor: &cursor)))
            }
            for _ in 0..<(config.gdnValueHeads * config.gdnValueDim * config.gdnKeyDim) {
                recurrent.append(Float(bitPattern: readBigEndianUInt32(data, cursor: &cursor)))
            }
        }
    }
}

func readBigEndianUInt32(_ data: Data, cursor: inout Int) -> UInt32 {
    guard cursor + 4 <= data.count else { return 0 }
    let value = (UInt32(data[cursor]) << 24) | (UInt32(data[cursor + 1]) << 16)
        | (UInt32(data[cursor + 2]) << 8) | UInt32(data[cursor + 3])
    cursor += 4
    return value
}

func encodeStreams(_ streams: [[Float]]) -> Data {
    var data = Data()
    for stream in streams {
        for value in stream { data.appendBigEndian(value.bitPattern) }
    }
    return data
}

func decodeStreams(_ data: Data, streams: Int, hidden: Int) throws -> [[Float]] {
    guard data.count == streams * hidden * 4 else {
        throw StageError.handoff("Activation frame has \(data.count) bytes, expected \(streams * hidden * 4)")
    }
    var result: [[Float]] = []
    var cursor = 0
    for _ in 0..<streams {
        var row: [Float] = []
        row.reserveCapacity(hidden)
        for _ in 0..<hidden {
            row.append(Float(bitPattern: readBigEndianUInt32(data, cursor: &cursor)))
        }
        result.append(row)
    }
    return result
}

func encodeCombinedStates(_ states: [Data]) -> Data {
    var data = Data()
    for state in states {
        data.appendBigEndian(UInt32(state.count))
        data.append(state)
    }
    return data
}

func decodeCombinedStates(_ data: Data, count: Int) throws -> [Data] {
    var result: [Data] = []
    var cursor = 0
    for _ in 0..<count {
        guard cursor + 4 <= data.count else { throw StageError.handoff("Reference state table is short") }
        let length = Int((UInt32(data[cursor]) << 24) | (UInt32(data[cursor + 1]) << 16)
            | (UInt32(data[cursor + 2]) << 8) | UInt32(data[cursor + 3]))
        cursor += 4
        guard length > 0, cursor + length <= data.count else {
            throw StageError.handoff("Reference state entry is out of bounds")
        }
        result.append(data.subdata(in: cursor..<(cursor + length)))
        cursor += length
    }
    guard cursor == data.count else { throw StageError.handoff("Reference state table has trailing bytes") }
    return result
}

func encodeStateFrames(data: Data, streamID: UUID, epoch: UInt64, boundary: UInt16,
                       maxPayloadBytes: Int) throws -> [Data] {
    var encoder = try StageHandoffEncoder(data: data, kind: .kvSnapshot, streamID: streamID, epoch: epoch,
                                          boundary: boundary, maxPayloadBytes: maxPayloadBytes)
    var frames: [Data] = []
    while let frame = try encoder.nextFrame() { frames.append(frame) }
    return frames
}

func decodeStateFrames(frames: [Data], streamID: UUID, epoch: UInt64, boundary: UInt16,
                       maxPayloadBytes: Int) throws -> Data {
    var receiver = try StageHandoffReceiver(kind: .kvSnapshot, streamID: streamID, epoch: epoch,
                                            boundary: boundary, maxPayloadBytes: maxPayloadBytes)
    var data = Data()
    for frame in frames { data.append(try receiver.ingest(frame)) }
    try receiver.finish()
    return data
}

public final class StageReferenceSoloModel {
    let weights: StageReferenceWeights
    let config: StageReferenceConfig
    let executors: [StageReferenceLayerExecutor]
    public private(set) var position = 0

    public init(config: StageReferenceConfig) {
        let generated = StageReferenceWeights(config)
        self.config = config
        self.weights = generated
        self.executors = (0..<config.layers).map {
            StageReferenceLayerExecutor(index: $0, weights: generated.layers[$0], config: config)
        }
    }

    public func prefill(_ tokens: [Int]) throws -> [Float] {
        guard !tokens.isEmpty else { throw StageError.invalidGeometry("Reference prefill needs tokens") }
        var logits: [Float] = []
        for token in tokens { logits = try decode(token) }
        return logits
    }

    public func decode(_ token: Int) throws -> [Float] {
        guard (0..<config.vocabulary).contains(token) else {
            throw StageError.invalidGeometry("Reference token \(token) is outside the vocabulary")
        }
        var streams = weights.embed(token)
        for executor in executors { streams = executor.forward(streams) }
        position += 1
        return weights.logits(streams)
    }

    public func greedy(_ logits: [Float]) -> Int { weights.greedy(logits) }

    public func generate(prompt: [Int], outputs: Int) throws -> [Int] {
        guard outputs > 0 else { return [] }
        var logits = try prefill(prompt)
        var result: [Int] = []
        var token = weights.greedy(logits)
        result.append(token)
        for _ in 1..<outputs {
            logits = try decode(token)
            token = weights.greedy(logits)
            result.append(token)
        }
        return result
    }

    /// Deterministic state bytes of the layers in `layers`, wrapped in
    /// hand-off frames sharing one stream identity, epoch and split boundary.
    public func stateFrames(layers: Range<Int>, boundary: UInt16, streamID: UUID, epoch: UInt64,
                            maxPayloadBytes: Int = StageHandoffHeader.maximumPayloadBytes) throws -> [Data] {
        let range = layers.clamp(to: 0..<config.layers)
        let blob = encodeCombinedStates(range.map { executors[$0].encodeState() })
        return try encodeStateFrames(data: blob, streamID: streamID, epoch: epoch,
                                     boundary: boundary, maxPayloadBytes: maxPayloadBytes)
    }

    public func loadState(frames: [Data], layers: Range<Int>, boundary: UInt16, streamID: UUID, epoch: UInt64,
                          maxPayloadBytes: Int = StageHandoffHeader.maximumPayloadBytes) throws {
        let range = layers.clamp(to: 0..<config.layers)
        let blob = try decodeStateFrames(frames: frames, streamID: streamID, epoch: epoch,
                                         boundary: boundary, maxPayloadBytes: maxPayloadBytes)
        let states = try decodeCombinedStates(blob, count: range.count)
        for (offset, layer) in range.enumerated() { try executors[layer].decodeState(states[offset]) }
    }
}

public final class StageReferenceStagedModel {
    let weights: StageReferenceWeights
    let config: StageReferenceConfig
    public let cut: Int
    let streamID: UUID
    let epochBase: UInt64
    let maxFramePayload: Int
    let stage0: [StageReferenceLayerExecutor]
    let stage1: [StageReferenceLayerExecutor]
    public private(set) var position = 0
    public private(set) var activationFrameCount = 0
    public private(set) var activationByteCount = 0

    public init(config: StageReferenceConfig, cut: Int, streamID: UUID = UUID(),
                epochBase: UInt64 = 1, maxFramePayload: Int = StageHandoffHeader.maximumPayloadBytes) throws {
        guard (1..<config.layers).contains(cut) else {
            throw StageError.invalidCut(cut: cut, layerCount: config.layers)
        }
        _ = try StageHandoffReceiver(kind: .activation, streamID: streamID, epoch: epochBase,
                                 boundary: UInt16(cut), maxPayloadBytes: maxFramePayload)
        let generated = StageReferenceWeights(config)
        self.config = config
        self.cut = cut
        self.weights = generated
        self.streamID = streamID
        self.epochBase = epochBase
        self.maxFramePayload = maxFramePayload
        self.stage0 = (0..<cut).map {
            StageReferenceLayerExecutor(index: $0, weights: generated.layers[$0], config: config)
        }
        self.stage1 = (cut..<config.layers).map {
            StageReferenceLayerExecutor(index: $0, weights: generated.layers[$0], config: config)
        }
    }

    public func prefill(_ tokens: [Int], chunkTokens: Int = 1) throws -> [Float] {
        guard !tokens.isEmpty else { throw StageError.invalidGeometry("Reference prefill needs tokens") }
        guard chunkTokens > 0 else { throw StageError.invalidGeometry("Chunk tokens must be positive") }
        var logits: [Float] = []
        var start = 0
        while start < tokens.count {
            let end = min(start + chunkTokens, tokens.count)
            logits = try prefillChunk(Array(tokens[start..<end]))
            start = end
        }
        return logits
    }

    public func prefillChunk(_ tokens: [Int]) throws -> [Float] {
        guard !tokens.isEmpty else { throw StageError.invalidGeometry("Reference chunk needs tokens") }
        var logits: [Float] = []
        for token in tokens { logits = try processToken(token) }
        return logits
    }

    public func decode(_ token: Int) throws -> [Float] {
        try processToken(token)
    }

    private func processToken(_ token: Int) throws -> [Float] {
        guard (0..<config.vocabulary).contains(token) else {
            throw StageError.invalidGeometry("Reference token \(token) is outside the vocabulary")
        }
        var streams = weights.embed(token)
        for executor in stage0 { streams = executor.forward(streams) }
        let payload = encodeStreams(streams)
        let epoch = epochBase &+ UInt64(position)
        var encoder = try StageHandoffEncoder(data: payload, kind: .activation, streamID: streamID,
                                              epoch: epoch, boundary: UInt16(cut), maxPayloadBytes: maxFramePayload)
        var receiver = try StageHandoffReceiver(kind: .activation, streamID: streamID, epoch: epoch,
                                                boundary: UInt16(cut), maxPayloadBytes: maxFramePayload)
        var assembled = Data()
        while let frame = try encoder.nextFrame() {
            let bytes = try receiver.ingest(frame)
            assembled.append(bytes)
            activationFrameCount += 1
            activationByteCount += bytes.count
        }
        try receiver.finish()
        streams = try decodeStreams(assembled, streams: config.residualStreams, hidden: config.hidden)
        for executor in stage1 { streams = executor.forward(streams) }
        position += 1
        return weights.logits(streams)
    }

    public func stateFrames(stage: Int, streamID: UUID, epoch: UInt64) throws -> [Data] {
        guard stage == 0 || stage == 1 else { throw StageError.invalidGeometry("A layer split has two stages") }
        let executors = stage == 0 ? stage0 : stage1
        let blob = encodeCombinedStates(executors.map { $0.encodeState() })
        return try encodeStateFrames(data: blob, streamID: streamID, epoch: epoch,
                                     boundary: UInt16(cut), maxPayloadBytes: maxFramePayload)
    }

    public func loadState(stage: Int, frames: [Data], streamID: UUID, epoch: UInt64) throws {
        guard stage == 0 || stage == 1 else { throw StageError.invalidGeometry("A layer split has two stages") }
        let executors = stage == 0 ? stage0 : stage1
        let blob = try decodeStateFrames(frames: frames, streamID: streamID, epoch: epoch,
                                         boundary: UInt16(cut), maxPayloadBytes: maxFramePayload)
        let states = try decodeCombinedStates(blob, count: executors.count)
        for (index, executor) in executors.enumerated() { try executor.decodeState(states[index]) }
    }

    public func greedy(_ logits: [Float]) -> Int { weights.greedy(logits) }

    public func generate(prompt: [Int], outputs: Int, chunkTokens: Int = 1) throws -> [Int] {
        guard outputs > 0 else { return [] }
        var logits = try prefill(prompt, chunkTokens: chunkTokens)
        var result: [Int] = []
        var token = weights.greedy(logits)
        result.append(token)
        for _ in 1..<outputs {
            logits = try decode(token)
            token = weights.greedy(logits)
            result.append(token)
        }
        return result
    }
}
