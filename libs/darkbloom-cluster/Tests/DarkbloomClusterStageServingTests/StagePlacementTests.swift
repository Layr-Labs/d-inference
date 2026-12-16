import Testing
@testable import DarkbloomClusterStageServing

@Suite("Layer-split placement prediction")
struct StagePlacementTests {
    private let qwen4 = StageModelGeometry.qwen4MoE35BA3B
    private let link = StageLinkModel.exampleRDMA

    private func mac(_ name: String, memory: Int = 192 << 30) -> StageDeviceProfile {
        StageDeviceProfile(name: name, prefillTokensPerSecond: 8300, decodeTokensPerSecond: 68,
                           availableMemoryBytes: memory, workspaceBytes: 2 << 30)
    }

    @Test func serialPredictionMatchesThePlannerEquation() throws {
        let devices = [mac("a"), mac("b")]
        let shape = StageRequestShape(promptTokens: 4096, outputTokens: 16, chunkTokens: 512)
        let cut = 20
        let prediction = try qwen4.predictPair(devices: devices, cut: cut, link: link, shape: shape, schedule: .serial)
        let share0 = Double(cut) / Double(qwen4.layerCount)
        let share1 = 1 - share0
        let perToken0 = share0 / devices[0].prefillTokensPerSecond
        let perToken1 = share1 / devices[1].prefillTokensPerSecond
        let chunks = shape.chunkCount
        let expectedFirst = Double(shape.promptTokens) * (perToken0 + perToken1)
            + Double(chunks) * link.hopSeconds(bytes: shape.chunkTokens * qwen4.boundaryBytesPerToken)
        #expect(abs(prediction.firstTokenSeconds - expectedFirst) < 1e-12)
        let expectedStep = share0 / devices[0].decodeTokensPerSecond + share1 / devices[1].decodeTokensPerSecond
            + link.decodeStepSeconds(boundaryBytesPerToken: qwen4.boundaryBytesPerToken)
        #expect(abs(prediction.decodeStepSeconds - expectedStep) < 1e-12)
        #expect(abs(prediction.requestSeconds - (expectedFirst + 15 * expectedStep)) < 1e-12)
    }

    @Test func lookaheadSingleChunkEqualsSerialAndMultiChunkIsFaster() throws {
        let devices = [mac("a"), mac("b")]
        let single = StageRequestShape(promptTokens: 512, outputTokens: 8, chunkTokens: 512)
        let serial = try qwen4.predictPair(devices: devices, cut: 20, link: link, shape: single, schedule: .serial)
        let lookahead = try qwen4.predictPair(devices: devices, cut: 20, link: link, shape: single, schedule: .oneChunkLookahead)
        #expect(abs(serial.firstTokenSeconds - lookahead.firstTokenSeconds) < 1e-12)

        let long = StageRequestShape(promptTokens: 32_768, outputTokens: 8, chunkTokens: 4096)
        let longSerial = try qwen4.predictPair(devices: devices, cut: 20, link: link, shape: long, schedule: .serial)
        let longLookahead = try qwen4.predictPair(devices: devices, cut: 20, link: link, shape: long, schedule: .oneChunkLookahead)
        #expect(longLookahead.firstTokenSeconds < longSerial.firstTokenSeconds)
        #expect(longLookahead.firstTokenSeconds > longSerial.firstTokenSeconds * 0.5)
    }

    @Test func equalMacsDecodeNoFasterButLongPromptFirstTokenFaster() throws {
        let devices = [mac("a"), mac("b")]
        let solo = try qwen4.predictSolo(device: devices[0], shape: StageRequestShape(promptTokens: 32_768, outputTokens: 1, chunkTokens: 4096))
        let pair = try qwen4.predictPair(devices: devices, cut: 20, link: link,
                                         shape: StageRequestShape(promptTokens: 32_768, outputTokens: 1, chunkTokens: 4096),
                                         schedule: .oneChunkLookahead)
        #expect(pair.decodeStepSeconds > solo.decodeStepSeconds)
        #expect(pair.firstTokenSeconds < solo.firstTokenSeconds * 0.6)

        let short = StageRequestShape(promptTokens: 512, outputTokens: 8, chunkTokens: 512)
        let soloShort = try qwen4.predictSolo(device: devices[0], shape: short)
        let pairShort = try qwen4.predictPair(devices: devices, cut: 20, link: link, shape: short, schedule: .oneChunkLookahead)
        #expect(pairShort.requestSeconds > soloShort.requestSeconds)
    }

    @Test func decidePlacementKeepsSoloShortAndChoosesPairLongOrCapacity() throws {
        let devices = [mac("a"), mac("b")]
        let short = try qwen4.decidePlacement(devices: devices, link: link,
                                              shape: StageRequestShape(promptTokens: 1024, outputTokens: 141, chunkTokens: 512))
        #expect(short.choice == .solo(device: 0))
        #expect(short.reason == .soloFaster)

        let long = try qwen4.decidePlacement(devices: devices, link: link,
                                             shape: StageRequestShape(promptTokens: 32_768, outputTokens: 141, chunkTokens: 4096))
        guard case let .pair(cut, schedule) = long.choice else {
            Issue.record("Expected the long request to choose a pair, got \(long.choice)")
            return
        }
        #expect(schedule == .oneChunkLookahead)
        #expect((19...21).contains(cut))
        #expect(long.reason == .pairFaster)

        let capacityShape = StageRequestShape(promptTokens: 200_000, outputTokens: 4, chunkTokens: 4096)
        let soloState = qwen4.stateBytes(layers: 0..<qwen4.layerCount, contextTokens: 200_004)
        let tightMemory = qwen4.totalWeightBytes + soloState + (2 << 30) - 1
        let tight = [mac("a", memory: tightMemory), mac("b", memory: tightMemory)]
        let capacity = try qwen4.decidePlacement(devices: tight, link: link, shape: capacityShape)
        #expect(capacity.reason == .capacityUnlock)
        guard case .pair = capacity.choice else {
            Issue.record("Expected a capacity-unlock pair choice, got \(capacity.choice)")
            return
        }
        #expect(capacity.solo.allSatisfy { !$0.fits })
        #expect(capacity.pair?.fits == true)
    }

    @Test func firstTokenCrossoverSeparatesPairFromSolo() throws {
        let devices = [mac("a"), mac("b")]
        let cut = 20
        let crossover = try #require(try qwen4.firstTokenCrossoverPrompt(
            devices: devices, cut: cut, link: link, outputTokens: 141, chunkTokens: 4096))
        #expect(crossover > 0)
        let at = StageRequestShape(promptTokens: crossover, outputTokens: 141, chunkTokens: 4096)
        let pairAt = try qwen4.predictPair(devices: devices, cut: cut, link: link, shape: at, schedule: .oneChunkLookahead)
        let soloAt = try qwen4.predictSolo(device: devices[0], shape: at)
        #expect(pairAt.firstTokenSeconds < soloAt.firstTokenSeconds)
        if crossover > 1 {
            let before = StageRequestShape(promptTokens: crossover - 1, outputTokens: 141, chunkTokens: 4096)
            let pairBefore = try qwen4.predictPair(devices: devices, cut: cut, link: link, shape: before, schedule: .oneChunkLookahead)
            let soloBefore = try qwen4.predictSolo(device: devices[0], shape: before)
            #expect(pairBefore.firstTokenSeconds >= soloBefore.firstTokenSeconds)
        }
    }

    @Test func gemma4PairPredictionsKeepFullLayersMemoryBound() throws {
        let devices = [mac("a", memory: 32 << 30), mac("b", memory: 32 << 30)]
        let shape = StageRequestShape(promptTokens: 32_768, outputTokens: 64, chunkTokens: 512)
        let cut = try #require(StageModelGeometry.gemma4_26B.balancedCut(contextTokens: 32_768 + 64))
        let prediction = try StageModelGeometry.gemma4_26B.predictPair(
            devices: devices, cut: cut, link: link, shape: shape, schedule: .oneChunkLookahead)
        #expect(prediction.fits)
        #expect(prediction.firstTokenSeconds < 10)
        let quote = try StageModelGeometry.gemma4_26B.quote(cut: cut, contextTokens: 32_832)
        #expect(quote.ranks.allSatisfy { $0.weightBytes < 12 << 30 })
        #expect(quote.ranks.allSatisfy { $0.stateBytes < 4 << 30 })
    }

    @Test func capacityQueryHonorsDeclaredMaximumContext() {
        let gemma = StageModelGeometry.gemma4_26B
        let devices = [mac("a", memory: 192 << 30), mac("b", memory: 192 << 30)]
        let cut = 15
        let atCap = gemma.concurrentRequestCapacity(contextTokens: gemma.maximumContextTokens, devices: devices, cut: cut)
        #expect(atCap.soloRequestsByDevice.allSatisfy { $0 > 0 })
        #expect((atCap.pairRequests ?? 0) > 0)
        let over = gemma.concurrentRequestCapacity(contextTokens: 1_048_576, devices: devices, cut: cut)
        #expect(over.soloRequestsByDevice.allSatisfy { $0 == 0 })
        #expect(over.pairRequests == 0)
        let zero = gemma.concurrentRequestCapacity(contextTokens: 0, devices: devices, cut: cut)
        #expect(zero.soloRequestsByDevice.allSatisfy { $0 == 0 })
        #expect(zero.pairRequests == 0)
        let noCut = gemma.concurrentRequestCapacity(contextTokens: 1_048_576, devices: devices, cut: nil)
        #expect(noCut.pairRequests == nil)
    }

    @Test func invalidShapesAreRefused() throws {
        #expect(throws: StageError.self) {
            _ = try qwen4.predictPair(devices: [mac("a")], cut: 20, link: link,
                                      shape: StageRequestShape(promptTokens: 1, outputTokens: 1, chunkTokens: 1),
                                      schedule: .serial)
        }
        #expect(throws: StageError.self) {
            _ = try qwen4.predictSolo(device: mac("a"), shape: StageRequestShape(promptTokens: 0, outputTokens: 1, chunkTokens: 1))
        }
    }
}
