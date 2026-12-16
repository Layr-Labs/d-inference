import Testing
@testable import DarkbloomClusterStageServing

@Suite("Two-stage schedule simulator")
struct StageSchedulerTests {
    private let geometry = StageModelGeometry.qwen4MoE35BA3B
    private let link = StageLinkModel.exampleRDMA
    private func mac(_ name: String) -> StageDeviceProfile {
        StageDeviceProfile(name: name, prefillTokensPerSecond: 8300, decodeTokensPerSecond: 68,
                           availableMemoryBytes: 192 << 30, workspaceBytes: 2 << 30)
    }

    private func assertInvariants(_ result: StageScheduleResult, requests: [StageRequest], cut: Int,
                                  configuration: StageScheduleConfiguration) {
        let boundary = geometry.boundaryBytesPerToken
        let stage0 = result.operations.filter { $0.stage == 0 }.sorted { $0.startTime < $1.startTime }
        let stage1 = result.operations.filter { $0.stage == 1 }.sorted { $0.startTime < $1.startTime }
        for (lhs, rhs) in zip(stage0, stage0.dropFirst()) {
            #expect(lhs.finishTime <= rhs.startTime + 1e-9)
        }
        for (lhs, rhs) in zip(stage1, stage1.dropFirst()) {
            #expect(lhs.finishTime <= rhs.startTime + 1e-9)
        }
        #expect(result.maximumPrefetchChunks <= configuration.prefetchChunks)
        for request in requests {
            let request0Chunks = stage0.filter { $0.requestID == request.id && $0.kind == .prefillChunk }
            let request1Chunks = stage1.filter { $0.requestID == request.id && $0.kind == .prefillChunk }
            let request0Decodes = stage0.filter { $0.requestID == request.id && $0.kind == .decodeStep }
            let request1Decodes = stage1.filter { $0.requestID == request.id && $0.kind == .decodeStep }
            #expect(request0Chunks.count == request1Chunks.count)
            #expect(request0Decodes.count == request1Decodes.count)
            #expect(request0Decodes.count == request.outputTokens - 1)
            for index in request1Chunks.indices {
                let source = request0Chunks[index], target = request1Chunks[index]
                let hop = link.hopSeconds(bytes: source.tokens * boundary)
                #expect(target.startTime >= source.finishTime + hop - 1e-9)
                #expect(target.tokens == source.tokens)
            }
            let summary = result.requests.first { $0.id == request.id }!
            let firstChunk = request1Chunks.last!
            #expect(abs(summary.firstTokenTime - firstChunk.finishTime) < 1e-9)
            for index in request1Decodes.indices {
                let source = request0Decodes[index], target = request1Decodes[index]
                #expect(target.startTime >= source.finishTime + link.hopSeconds(bytes: boundary) - 1e-9)
            }
            if !request0Decodes.isEmpty {
                let first = request0Decodes[0]
                #expect(first.startTime >= firstChunk.finishTime + link.hopSeconds(bytes: link.tokenFrameBytes) - 1e-9)
                for index in 1..<request0Decodes.count {
                    let previous = request1Decodes[index - 1]
                    #expect(request0Decodes[index].startTime >= previous.finishTime
                        + link.hopSeconds(bytes: link.tokenFrameBytes) - 1e-9)
                }
            }
            if let lastDecode = request1Decodes.last {
                #expect(abs(summary.completionTime - lastDecode.finishTime) < 1e-9)
            } else {
                #expect(abs(summary.completionTime - summary.firstTokenTime) < 1e-9)
            }
        }
        #expect(abs(result.makespan - (result.requests.map(\.completionTime).max() ?? 0)) < 1e-12)
    }

    @Test func serialScheduleReproducesThePlacementPrediction() throws {
        let devices = [mac("a"), mac("b")]
        let request = StageRequest(id: 1, arrivalTime: 0, promptTokens: 4096, outputTokens: 16, chunkTokens: 512)
        let result = try StageScheduleSimulator.run(
            requests: [request], geometry: geometry, cut: 20, devices: devices, link: link,
            configuration: .serial)
        assertInvariants(result, requests: [request], cut: 20, configuration: .serial)
        let prediction = try geometry.predictPair(
            devices: devices, cut: 20, link: link,
            shape: StageRequestShape(promptTokens: 4096, outputTokens: 16, chunkTokens: 512), schedule: .serial)
        let served = result.requests[0]
        #expect(abs(served.firstTokenTime - prediction.firstTokenSeconds) < 1e-9)
        #expect(abs(served.completionTime - prediction.requestSeconds) < 1e-9)
        let step = prediction.decodeStepSeconds
        #expect(abs((served.completionTime - served.firstTokenTime) - 15 * step) < 1e-9)
    }

    @Test func lookaheadSingleChunkMatchesSerialAndMultiChunkOverlapsTransfers() throws {
        let devices = [mac("a"), mac("b")]
        let single = StageRequest(id: 1, arrivalTime: 0, promptTokens: 512, outputTokens: 8, chunkTokens: 512)
        let serial = try StageScheduleSimulator.run(
            requests: [single], geometry: geometry, cut: 20, devices: devices, link: link, configuration: .serial)
        let lookahead = try StageScheduleSimulator.run(
            requests: [single], geometry: geometry, cut: 20, devices: devices, link: link, configuration: .lookahead)
        #expect(abs(serial.requests[0].completionTime - lookahead.requests[0].completionTime) < 1e-9)
        assertInvariants(lookahead, requests: [single], cut: 20, configuration: .lookahead)

        let long = StageRequest(id: 1, arrivalTime: 0, promptTokens: 8192, outputTokens: 8, chunkTokens: 1024)
        let longSerial = try StageScheduleSimulator.run(
            requests: [long], geometry: geometry, cut: 20, devices: devices, link: link, configuration: .serial)
        let longLookahead = try StageScheduleSimulator.run(
            requests: [long], geometry: geometry, cut: 20, devices: devices, link: link, configuration: .lookahead)
        assertInvariants(longLookahead, requests: [long], cut: 20, configuration: .lookahead)
        #expect(longLookahead.requests[0].firstTokenTime < longSerial.requests[0].firstTokenTime)
        // The simulator overlaps the transfer with the other stage's work; the
        // placement formula is its conservative upper bound.
        let prediction = try geometry.predictPair(
            devices: devices, cut: 20, link: link,
            shape: StageRequestShape(promptTokens: 8192, outputTokens: 8, chunkTokens: 1024), schedule: .oneChunkLookahead)
        #expect(longLookahead.requests[0].firstTokenTime <= prediction.firstTokenSeconds + 1e-9)
        #expect(longLookahead.requests[0].completionTime <= prediction.requestSeconds + 1e-9)
    }

    @Test func stageAwareInterleavesConcurrentRequestsWithoutStallingEitherStage() throws {
        let devices = [mac("a"), mac("b")]
        let requests = [
            StageRequest(id: 1, arrivalTime: 0, promptTokens: 16_384, outputTokens: 8, chunkTokens: 1024),
            StageRequest(id: 2, arrivalTime: 0, promptTokens: 1024, outputTokens: 64, chunkTokens: 512),
        ]
        let oneAtATime = try StageScheduleSimulator.run(
            requests: requests, geometry: geometry, cut: 20, devices: devices, link: link,
            configuration: .lookahead)
        assertInvariants(oneAtATime, requests: requests, cut: 20, configuration: .lookahead)

        let adaptiveConfig = StageScheduleConfiguration.stageAware(maxActiveRequests: 2, prefetchChunks: 1, priority: .oldestReady)
        let adaptive = try StageScheduleSimulator.run(
            requests: requests, geometry: geometry, cut: 20, devices: devices, link: link, configuration: adaptiveConfig)
        assertInvariants(adaptive, requests: requests, cut: 20, configuration: adaptiveConfig)
        #expect(adaptive.makespan < oneAtATime.makespan)
        #expect(adaptive.requests[1].completionTime < oneAtATime.requests[1].completionTime)
        #expect(adaptive.requests[0].outputTokens == 8)
        #expect(adaptive.requests[1].outputTokens == 64)

        // Same seed and inputs give the same schedule.
        let repeated = try StageScheduleSimulator.run(
            requests: requests, geometry: geometry, cut: 20, devices: devices, link: link, configuration: adaptiveConfig)
        #expect(repeated == adaptive)
    }

    @Test func decodeFirstPriorityChangesWhichReadyOperationRunsFirst() throws {
        let devices = [mac("a"), mac("b")]
        let requests = [
            StageRequest(id: 1, arrivalTime: 0, promptTokens: 512, outputTokens: 16, chunkTokens: 512),
            StageRequest(id: 2, arrivalTime: 0, promptTokens: 512, outputTokens: 16, chunkTokens: 512),
            StageRequest(id: 3, arrivalTime: 0, promptTokens: 4096, outputTokens: 8, chunkTokens: 512),
        ]
        let oldest = try StageScheduleSimulator.run(
            requests: requests, geometry: geometry, cut: 20, devices: devices, link: link,
            configuration: .stageAware(maxActiveRequests: 3, prefetchChunks: 1, priority: .oldestReady))
        let decode = try StageScheduleSimulator.run(
            requests: requests, geometry: geometry, cut: 20, devices: devices, link: link,
            configuration: .stageAware(maxActiveRequests: 3, prefetchChunks: 1, priority: .decodeFirst))
        assertInvariants(oldest, requests: requests, cut: 20, configuration: .stageAware(maxActiveRequests: 3, prefetchChunks: 1, priority: .oldestReady))
        assertInvariants(decode, requests: requests, cut: 20, configuration: .stageAware(maxActiveRequests: 3, prefetchChunks: 1, priority: .decodeFirst))
        #expect(oldest.operations != decode.operations)
    }

    @Test func prefetchBoundIsEnforcedAndSerialRefusesLookaheadSettings() throws {
        let devices = [mac("a"), mac("b")]
        let request = StageRequest(id: 1, arrivalTime: 0, promptTokens: 4096, outputTokens: 4, chunkTokens: 512)
        let bounded = try StageScheduleSimulator.run(
            requests: [request], geometry: geometry, cut: 20, devices: devices, link: link,
            configuration: .stageAware(maxActiveRequests: 1, prefetchChunks: 0, priority: .oldestReady))
        #expect(bounded.maximumPrefetchChunks == 0)
        #expect(throws: StageError.self) {
            _ = try StageScheduleSimulator.run(
                requests: [request], geometry: geometry, cut: 20, devices: devices, link: link,
                configuration: StageScheduleConfiguration(policy: .serialPipeline, maxActiveRequests: 1,
                                                          prefetchChunks: 1, priority: .fifo))
        }
        #expect(throws: StageError.self) {
            _ = try StageScheduleSimulator.run(
                requests: [request], geometry: geometry, cut: 0, devices: devices, link: link,
                configuration: .serial)
        }
        for prefetch in [0, 2] {
            #expect(throws: StageError.self) {
                _ = try StageScheduleSimulator.run(
                    requests: [request], geometry: geometry, cut: 20, devices: devices, link: link,
                    configuration: StageScheduleConfiguration(policy: .oneChunkLookahead, maxActiveRequests: 1,
                                                              prefetchChunks: prefetch, priority: .fifo))
            }
        }
    }

    @Test func singleOutputRequestCompletesAtFirstToken() throws {
        let devices = [mac("a"), mac("b")]
        let request = StageRequest(id: 3, arrivalTime: 0.25, promptTokens: 512, outputTokens: 1, chunkTokens: 512)
        let result = try StageScheduleSimulator.run(
            requests: [request], geometry: geometry, cut: 20, devices: devices, link: link, configuration: .lookahead)
        assertInvariants(result, requests: [request], cut: 20, configuration: .lookahead)
        #expect(result.requests[0].firstTokenTime == result.requests[0].completionTime)
        #expect(result.requests[0].firstTokenSeconds > 0)
    }
}
