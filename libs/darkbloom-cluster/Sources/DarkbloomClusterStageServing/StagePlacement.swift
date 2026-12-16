import Foundation

public enum StagePrefillMode: String, Codable, Sendable, CaseIterable {
    /// Every chunk passes rank 0 then rank 1 before the next chunk starts.
    case serial
    /// Rank 0 runs chunk N+1 while rank 1 runs chunk N (`one_chunk_lookahead_v1`).
    case oneChunkLookahead
}

public struct StageDeviceProfile: Equatable, Sendable {
    public var name: String
    /// Whole-model rates measured on this Mac alone (rested or sustained, the
    /// same figures the placement planner consumes).
    public var prefillTokensPerSecond: Double
    public var decodeTokensPerSecond: Double
    public var availableMemoryBytes: Int
    /// Workspace and transient allowance kept beside weights and request state.
    public var workspaceBytes: Int

    public init(name: String, prefillTokensPerSecond: Double, decodeTokensPerSecond: Double,
                availableMemoryBytes: Int, workspaceBytes: Int) {
        self.name = name
        self.prefillTokensPerSecond = prefillTokensPerSecond
        self.decodeTokensPerSecond = decodeTokensPerSecond
        self.availableMemoryBytes = availableMemoryBytes
        self.workspaceBytes = workspaceBytes
    }
}

/// Link costs a layer split actually pays: one-hand-off record fixed cost and
/// per-byte cost plus the small token-return frame. Values are passed in from
/// the pair's measured probe (`ClusterLinkCosts`) or the assumed reduction
/// when no load has measured the link; `exampleRDMA` is the conservative end
/// of the public two-Mac measurements (O16-10X-DIST: RDMA small record about
/// 8–12 us, 7–9 GB/s on Thunderbolt 5) for offline modelling only.
public struct StageLinkModel: Equatable, Sendable {
    public var recordFixedSeconds: Double
    public var recordSecondsPerByte: Double
    public var tokenFrameBytes: Int
    public var name: String

    public init(name: String = "measured", recordFixedSeconds: Double, recordSecondsPerByte: Double,
                tokenFrameBytes: Int = 64) {
        self.name = name
        self.recordFixedSeconds = recordFixedSeconds
        self.recordSecondsPerByte = recordSecondsPerByte
        self.tokenFrameBytes = tokenFrameBytes
    }

    public static let exampleRDMA = StageLinkModel(
        name: "example TB5 RDMA (12 us fixed, 7.5 GB/s)",
        recordFixedSeconds: 12e-6, recordSecondsPerByte: 1 / 7.5e9, tokenFrameBytes: 64)

    public static let assumedFree = StageLinkModel(
        name: "unmeasured transfers free", recordFixedSeconds: 0, recordSecondsPerByte: 0)

    public func hopSeconds(bytes: Int) -> Double {
        guard bytes > 0 else { return 0 }
        return recordFixedSeconds + Double(bytes) * recordSecondsPerByte
    }

    public func decodeStepSeconds(boundaryBytesPerToken: Int) -> Double {
        hopSeconds(bytes: boundaryBytesPerToken) + hopSeconds(bytes: tokenFrameBytes)
    }
}

public struct StageRequestShape: Equatable, Sendable {
    public var promptTokens: Int
    public var outputTokens: Int
    public var chunkTokens: Int

    public init(promptTokens: Int, outputTokens: Int, chunkTokens: Int) {
        self.promptTokens = promptTokens
        self.outputTokens = outputTokens
        self.chunkTokens = chunkTokens
    }

    public var chunkCount: Int {
        guard promptTokens > 0, chunkTokens > 0 else { return 0 }
        return (promptTokens + chunkTokens - 1) / chunkTokens
    }

    public var lastChunkTokens: Int {
        guard promptTokens > 0, chunkTokens > 0 else { return 0 }
        let tail = promptTokens % chunkTokens
        return tail == 0 ? min(chunkTokens, promptTokens) : tail
    }
}

/// Model-level prediction for one placement and one request shape. The
/// prefill equations are the placement planner's own
/// (`ClusterPlacementPlanner.prediction`): per-token stage costs are the
/// stage's share of the layer cost at the device's measured rate, and a
/// lookahead first token is `prompt * slowest + chunk * (sum - slowest) + hops`.
public struct StagePlacementPrediction: Equatable, Sendable {
    public let mode: String
    public let firstTokenSeconds: Double
    public let prefillTokensPerSecond: Double
    public let decodeStepSeconds: Double
    public let decodeTokensPerSecond: Double
    public let requestSeconds: Double
    public let rankQuotes: [StageRankQuote]
    public let rankFits: [Bool]

    public var fits: Bool { rankFits.allSatisfy { $0 } }
}

public enum StagePlacementChoice: Equatable, Sendable {
    case solo(device: Int)
    case pair(cut: Int, schedule: StagePrefillMode)
    case none
}

public enum StagePlacementReason: String, Codable, Sendable {
    case soloFaster
    case pairFaster
    case capacityUnlock
    case nothingFits
}

public struct StagePlacementDecision: Equatable, Sendable {
    public let choice: StagePlacementChoice
    public let reason: StagePlacementReason
    public let solo: [StagePlacementPrediction]
    public let pair: StagePlacementPrediction?
    public let soloMaxContextTokens: [Int]
    public let pairMaxContextTokens: [Int]?
}

extension StageModelGeometry {
    /// One Mac runs the whole model alone.
    public func predictSolo(device: StageDeviceProfile, shape: StageRequestShape) throws -> StagePlacementPrediction {
        guard shape.promptTokens > 0, shape.outputTokens > 0, shape.chunkTokens > 0 else {
            throw StageError.invalidGeometry("Request shape needs positive prompt, output and chunk counts")
        }
        guard device.prefillTokensPerSecond > 0, device.decodeTokensPerSecond > 0 else {
            throw StageError.invalidGeometry("Device rates must be positive")
        }
        let context = shape.promptTokens + shape.outputTokens
        let weights = totalWeightBytes
        let state = stateBytes(layers: 0..<layerCount, contextTokens: context)
        let total = weights + state
        let fits = total + device.workspaceBytes <= device.availableMemoryBytes
        let first = Double(shape.promptTokens) / device.prefillTokensPerSecond
        let step = 1 / device.decodeTokensPerSecond
        let request = first + Double(max(0, shape.outputTokens - 1)) * step
        let quote = StageRankQuote(rank: 0, layers: 0..<layerCount, weightBytes: weights, stateBytes: state, totalBytes: total)
        return StagePlacementPrediction(
            mode: "solo", firstTokenSeconds: first,
            prefillTokensPerSecond: Double(shape.promptTokens) / first,
            decodeStepSeconds: step, decodeTokensPerSecond: device.decodeTokensPerSecond,
            requestSeconds: request, rankQuotes: [quote], rankFits: [fits])
    }

    /// Two Macs run a layer split at `cut` (rank 0: `0..<cut`, rank 1 the
    /// rest). Tail hops use the link's per-record cost.
    public func predictPair(devices: [StageDeviceProfile], cut: Int, link: StageLinkModel,
                            shape: StageRequestShape, schedule: StagePrefillMode) throws -> StagePlacementPrediction {
        guard devices.count == 2 else { throw StageError.invalidGeometry("A layer split runs two ranks") }
        guard shape.promptTokens > 0, shape.outputTokens > 0, shape.chunkTokens > 0 else {
            throw StageError.invalidGeometry("Request shape needs positive prompt, output and chunk counts")
        }
        guard devices.allSatisfy({ $0.prefillTokensPerSecond > 0 && $0.decodeTokensPerSecond > 0 }) else {
            throw StageError.invalidGeometry("Device rates must be positive")
        }
        let quote = try self.quote(cut: cut, contextTokens: shape.promptTokens + shape.outputTokens)
        let totalLayers = Double(layerCount)
        let share0 = Double(cut) / totalLayers, share1 = 1 - share0
        let prefillPerToken = [
            share0 / devices[0].prefillTokensPerSecond,
            share1 / devices[1].prefillTokensPerSecond,
        ]
        let decodeStage = [
            share0 / devices[0].decodeTokensPerSecond,
            share1 / devices[1].decodeTokensPerSecond,
        ]
        let slowest = prefillPerToken.max() ?? 0
        let sum = prefillPerToken.reduce(0, +)
        let chunk = min(shape.chunkTokens, shape.promptTokens)
        let chunks = shape.chunkCount
        var first: Double
        switch schedule {
        case .serial:
            first = Double(shape.promptTokens) * sum
        case .oneChunkLookahead:
            first = Double(shape.promptTokens) * slowest + Double(chunk) * (sum - slowest)
        }
        first += Double(chunks) * link.hopSeconds(bytes: chunk * boundaryBytesPerToken)
        let step = decodeStage[0] + decodeStage[1] + link.decodeStepSeconds(boundaryBytesPerToken: boundaryBytesPerToken)
        let request = first + Double(max(0, shape.outputTokens - 1)) * step
        let rankFits = zip(quote.ranks, devices).map { rank, device in
            rank.totalBytes + device.workspaceBytes <= device.availableMemoryBytes
        }
        return StagePlacementPrediction(
            mode: "pair-layer-split(\(schedule.rawValue))", firstTokenSeconds: first,
            prefillTokensPerSecond: Double(shape.promptTokens) / first,
            decodeStepSeconds: step, decodeTokensPerSecond: 1 / step,
            requestSeconds: request, rankQuotes: quote.ranks, rankFits: rankFits)
    }

    /// Largest context each Mac can hold alone in its current memory.
    public func soloMaxContextTokens(device: StageDeviceProfile) -> Int {
        maximumContextTokens(layers: 0..<layerCount, rank: 0, ranks: 1,
                             availableBytes: device.availableMemoryBytes, workspaceBytes: device.workspaceBytes)
    }

    /// Largest context each rank can hold at `cut`; the pair serves up to the
    /// smaller of the two caps.
    public func pairMaxContextTokens(devices: [StageDeviceProfile], cut: Int) -> [Int]? {
        guard devices.count == 2, (1..<layerCount).contains(cut) else { return nil }
        let ranges = [0..<cut, cut..<layerCount]
        return zip(devices, ranges.enumerated()).map { device, pair in
            maximumContextTokens(layers: pair.element, rank: pair.offset, ranks: 2,
                                 availableBytes: device.availableMemoryBytes, workspaceBytes: device.workspaceBytes)
        }
    }

    /// Chooses between the faster solo Mac and the best fitting layer split at
    /// `shape`. A pair is chosen when the best solo placement does not fit
    /// (capacity unlock) or predicts at least `pairMargin` faster; otherwise
    /// the faster solo Mac is kept. This is the measured-cost decision policy
    /// the prototype recommends reading at request admission, not a new
    /// default placement for existing families.
    public func decidePlacement(devices: [StageDeviceProfile], link: StageLinkModel, shape: StageRequestShape,
                                schedule: StagePrefillMode = .oneChunkLookahead,
                                pairMargin: Double = 0.05) throws -> StagePlacementDecision {
        guard devices.count == 2 else { throw StageError.invalidGeometry("The two-Mac decision needs two devices") }
        let solo = try devices.map { try predictSolo(device: $0, shape: shape) }
        let bestSolo = solo.enumerated().filter { $0.element.fits }.min { $0.element.requestSeconds < $1.element.requestSeconds }
        var bestPair: StagePlacementPrediction?
        var bestCut: Int?
        for cut in 1..<layerCount {
            let candidate = try predictPair(devices: devices, cut: cut, link: link, shape: shape, schedule: schedule)
            guard candidate.fits else { continue }
            if let current = bestPair {
                if candidate.requestSeconds < current.requestSeconds
                    || (candidate.requestSeconds == current.requestSeconds && (bestCut ?? cut) > cut) {
                    bestPair = candidate
                    bestCut = cut
                }
            } else {
                bestPair = candidate
                bestCut = cut
            }
        }
        let soloContexts = devices.map(soloMaxContextTokens)
        let pairContexts = bestCut.flatMap { pairMaxContextTokens(devices: devices, cut: $0) }
        if let bestSolo {
            if let bestPair, let cut = bestCut,
               bestPair.requestSeconds < bestSolo.element.requestSeconds * (1 - pairMargin) {
                return StagePlacementDecision(choice: .pair(cut: cut, schedule: schedule), reason: .pairFaster,
                    solo: solo, pair: bestPair, soloMaxContextTokens: soloContexts, pairMaxContextTokens: pairContexts)
            }
            return StagePlacementDecision(choice: .solo(device: bestSolo.offset), reason: .soloFaster,
                solo: solo, pair: bestPair, soloMaxContextTokens: soloContexts, pairMaxContextTokens: pairContexts)
        }
        if let bestPair, let cut = bestCut {
            return StagePlacementDecision(choice: .pair(cut: cut, schedule: schedule), reason: .capacityUnlock,
                solo: solo, pair: bestPair, soloMaxContextTokens: soloContexts, pairMaxContextTokens: pairContexts)
        }
        return StagePlacementDecision(choice: .none, reason: .nothingFits,
            solo: solo, pair: bestPair, soloMaxContextTokens: soloContexts, pairMaxContextTokens: pairContexts)
    }

    /// How many requests at `contextTokens` fit beside weights and workspace on
    /// each Mac alone and on a layer-split pair. The pair pools weights and
    /// per-request state, so each rank counts only its own layer range.
    public func concurrentRequestCapacity(contextTokens: Int, devices: [StageDeviceProfile],
                                          cut: Int?) -> StageConcurrencyQuote {
        guard contextTokens > 0, contextTokens <= maximumContextTokens else {
            let pair: Int? = (cut != nil && devices.count == 2) ? 0 : nil
            return StageConcurrencyQuote(
                contextTokens: contextTokens, cut: cut,
                soloRequestsByDevice: Array(repeating: 0, count: devices.count), pairRequests: pair)
        }
        let solo = devices.map { device -> Int in
            let room = device.availableMemoryBytes - device.workspaceBytes - totalWeightBytes
            let perRequest = stateBytes(layers: 0..<layerCount, contextTokens: contextTokens)
            guard room >= 0, perRequest > 0 else { return 0 }
            return room / perRequest
        }
        var pair: Int?
        if let cut, devices.count == 2, (1..<layerCount).contains(cut) {
            let ranges = [0..<cut, cut..<layerCount]
            var caps: [Int] = []
            for rank in 0..<2 {
                let device = devices[rank]
                let weights = weightBytes(layers: ranges[rank], rank: rank, ranks: 2)
                let room = device.availableMemoryBytes - device.workspaceBytes - weights
                let perRequest = stateBytes(layers: ranges[rank], contextTokens: contextTokens)
                guard room >= 0, perRequest > 0 else {
                    caps.append(0)
                    continue
                }
                caps.append(room / perRequest)
            }
            pair = caps.min()
        }
        return StageConcurrencyQuote(contextTokens: contextTokens, cut: cut, soloRequestsByDevice: solo, pairRequests: pair)
    }
}

public struct StageConcurrencyQuote: Equatable, Sendable {
    public let contextTokens: Int
    public let cut: Int?
    public let soloRequestsByDevice: [Int]
    public let pairRequests: Int?
}

extension StageModelGeometry {
    /// The smallest prompt at which the pair's lookahead first token predicts
    /// sooner than the best solo Mac, with both placements fitting memory.
    public func firstTokenCrossoverPrompt(devices: [StageDeviceProfile], cut: Int, link: StageLinkModel,
                                          outputTokens: Int, chunkTokens: Int) throws -> Int? {
        guard devices.count == 2, (1..<layerCount).contains(cut) else { return nil }
        let share0 = Double(cut) / Double(layerCount), share1 = 1 - share0
        let stage = [share0 / devices[0].prefillTokensPerSecond, share1 / devices[1].prefillTokensPerSecond]
        let pairCostPerToken = stage.max() ?? 0
        let soloCostPerToken = 1 / max(devices[0].prefillTokensPerSecond, devices[1].prefillTokensPerSecond)
        let maximum = maximumContextTokens - outputTokens
        guard maximum > 0 else { return nil }
        for prompt in 1...maximum {
            let chunk = min(chunkTokens, prompt)
            let chunks = (prompt + chunkTokens - 1) / chunkTokens
            let soloFirst = Double(prompt) * soloCostPerToken
            let pairFirst = Double(prompt) * pairCostPerToken
                + Double(chunk) * ((stage[0] + stage[1]) - pairCostPerToken)
                + Double(chunks) * link.hopSeconds(bytes: chunk * boundaryBytesPerToken)
            if pairFirst < soloFirst {
                let shape = StageRequestShape(promptTokens: prompt, outputTokens: outputTokens, chunkTokens: chunkTokens)
                let solos = try devices.map { try predictSolo(device: $0, shape: shape) }
                let pair = try predictPair(devices: devices, cut: cut, link: link, shape: shape, schedule: .oneChunkLookahead)
                if pair.fits, solos.contains(where: \.fits) { return prompt }
            }
        }
        return nil
    }
}
