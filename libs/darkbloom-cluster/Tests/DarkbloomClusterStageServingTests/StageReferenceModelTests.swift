import Foundation
import Testing
@testable import DarkbloomClusterStageServing

@Suite("Reference stage-split exactness oracle")
struct StageReferenceModelTests {
    private let config = StageReferenceConfig()

    private func bits(_ values: [Float]) -> [UInt32] { values.map(\.bitPattern) }

    @Test(arguments: 1...7)
    func everyCutMatchesSoloLogitsAndTokensBitForBit(cut: Int) throws {
        let prompt = [3, 11, 4, 27, 9]
        let solo = StageReferenceSoloModel(config: config)
        let staged = try StageReferenceStagedModel(config: config, cut: cut, maxFramePayload: 7)
        let soloLogits = try solo.prefill(prompt)
        let stagedLogits = try staged.prefill(prompt, chunkTokens: 2)
        #expect(bits(stagedLogits) == bits(soloLogits))
        var soloToken = solo.weights.greedy(soloLogits)
        var stagedToken = staged.weights.greedy(stagedLogits)
        #expect(stagedToken == soloToken)
        for _ in 0..<7 {
            let a = try solo.decode(soloToken)
            let b = try staged.decode(stagedToken)
            #expect(bits(b) == bits(a))
            soloToken = solo.weights.greedy(a)
            stagedToken = staged.weights.greedy(b)
            #expect(stagedToken == soloToken)
        }
        #expect(staged.activationFrameCount > 0)
        #expect(staged.activationByteCount > 0)
    }

    @Test(arguments: [1, 2, 3, 4])
    func chunkedPrefillIsInvariantAndUsesSegmentedFrames(chunk: Int) throws {
        let prompt = [1, 5, 8, 13, 21, 2, 7]
        let soloLogits = try StageReferenceSoloModel(config: config).prefill(prompt)
        let staged = try StageReferenceStagedModel(config: config, cut: 3, maxFramePayload: 13)
        let stagedLogits = try staged.prefill(prompt, chunkTokens: chunk)
        #expect(bits(stagedLogits) == bits(soloLogits))
        // A 4-stream x 8 x 4-byte activation payload (128 bytes) in 13-byte frames.
        #expect(staged.activationFrameCount == prompt.count * 10)
    }

    @Test func stateHandoffThroughFramesContinuesExactly() throws {
        let prompt = [3, 9, 1, 17, 6, 2]
        let key = UUID()
        let cut = 3
        let solo = StageReferenceSoloModel(config: config)
        _ = try solo.prefill(prompt)
        let staged = try StageReferenceStagedModel(config: config, cut: cut, maxFramePayload: 11)
        let stage0Frames = try solo.stateFrames(layers: 0..<cut, boundary: UInt16(cut), streamID: key, epoch: 77, maxPayloadBytes: 11)
        let stage1Frames = try solo.stateFrames(layers: cut..<config.layers, boundary: UInt16(cut), streamID: key, epoch: 78, maxPayloadBytes: 11)
        try staged.loadState(stage: 0, frames: stage0Frames, streamID: key, epoch: 77)
        try staged.loadState(stage: 1, frames: stage1Frames, streamID: key, epoch: 78)
        var soloToken = solo.weights.greedy(try solo.decode(2))
        var stagedLogits = try staged.decode(2)
        var stagedToken = staged.weights.greedy(stagedLogits)
        // `solo.decode(2)` advanced both models once; staged.token must equal solo token.
        #expect(stagedToken == soloToken)
        for _ in 0..<5 {
            let a = try solo.decode(soloToken)
            let b = try staged.decode(stagedToken)
            #expect(bits(b) == bits(a))
            soloToken = solo.weights.greedy(a)
            stagedToken = staged.weights.greedy(b)
            #expect(stagedToken == soloToken)
        }
    }

    @Test func stateHandoffRejectsCorruptOrCrossStreamFrames() throws {
        let solo = StageReferenceSoloModel(config: config)
        _ = try solo.prefill([1, 2, 3])
        let key = UUID(), other = UUID()
        let frames = try solo.stateFrames(layers: 2..<config.layers, boundary: 2, streamID: key, epoch: 5, maxPayloadBytes: 32)
        let staged = try StageReferenceStagedModel(config: config, cut: 2, maxFramePayload: 32)
        #expect(throws: StageError.self) {
            try staged.loadState(stage: 1, frames: frames, streamID: other, epoch: 5)
        }
        var damaged = frames
        damaged[1] = Data(damaged[1].reversed())
        #expect(throws: StageError.self) {
            try staged.loadState(stage: 1, frames: damaged, streamID: key, epoch: 5)
        }
        // A refused load leaves the stage state at zero: a fresh model decodes
        // the same first token after the failure as before it.
        let fresh = try StageReferenceStagedModel(config: config, cut: 2, maxFramePayload: 32)
        #expect(bits(try fresh.decode(4)) == bits(try staged.decode(4)))
    }

    @Test func stagedStateCanMoveBetweenModelsExactly() throws {
        let key = UUID()
        let cut = 4
        let source = try StageReferenceStagedModel(config: config, cut: cut)
        _ = try source.prefill([2, 4, 6, 8], chunkTokens: 2)
        let stage0 = try source.stateFrames(stage: 0, streamID: key, epoch: 1)
        let stage1 = try source.stateFrames(stage: 1, streamID: key, epoch: 2)
        let destination = try StageReferenceStagedModel(config: config, cut: cut)
        try destination.loadState(stage: 0, frames: stage0, streamID: key, epoch: 1)
        try destination.loadState(stage: 1, frames: stage1, streamID: key, epoch: 2)
        var token = source.weights.greedy(try source.decode(5))
        #expect(token == destination.weights.greedy(try destination.decode(5)))
        for _ in 0..<4 {
            let a = try source.decode(token)
            let b = try destination.decode(token)
            #expect(bits(a) == bits(b))
            token = source.weights.greedy(a)
        }
    }

    @Test func fallbackContinuesTheReferenceModelToTheSameTokensAsSolo() throws {
        let prompt = [7, 3, 9, 1]
        let outputCount = 12
        let solo = StageReferenceSoloModel(config: config)
        let expected = try solo.generate(prompt: prompt, outputs: outputCount)

        let staged = try StageReferenceStagedModel(config: config, cut: 3, maxFramePayload: 17)
        var logits = try staged.prefill(prompt)
        var committed: [Int] = []
        var session = try StageServingSession(promptTokenIDs: prompt, outputCount: outputCount,
                                              capacity: StageSoloFallbackCapacity(
                                                featureEnabled: true, maximumSoloContextTokens: 4096,
                                                canReplayColdPrefix: true))
        try session.admit()
        try session.finishPrefill()
        var token = staged.weights.greedy(logits)
        try session.observePairedToken(ordinal: 0, token: token, committed: true)
        committed.append(token)
        for ordinal in 1..<4 {
            logits = try staged.decode(token)
            token = staged.weights.greedy(logits)
            try session.observePairedToken(ordinal: ordinal, token: token, committed: true)
            committed.append(token)
        }
        let decision = session.fault(.handoffStall(sequence: 9, waitedSeconds: 1.5))
        guard case let .continueSolo(promptIDs, committedIDs, remaining, replay) = decision.action else {
            Issue.record("Expected solo fallback, got \(decision.action)")
            return
        }
        #expect(promptIDs == prompt)
        #expect(committedIDs == committed)
        #expect(remaining == outputCount - committed.count)
        #expect(replay)
        #expect(committed == Array(expected.prefix(4)))

        let soloFallback = StageReferenceSoloModel(config: config)
        var fallbackLogits = try soloFallback.prefill(promptIDs + committedIDs)
        var tokenNext = soloFallback.weights.greedy(fallbackLogits)
        for _ in 0..<remaining {
            try session.acceptSoloToken(tokenNext)
            fallbackLogits = try soloFallback.decode(tokenNext)
            tokenNext = soloFallback.weights.greedy(fallbackLogits)
        }
        #expect(session.committedTokenIDs == expected)
    }

    @Test func disabledFallbackNeverRunsTheSoloPath() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 4,
                                              capacity: .disabled)
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 3, committed: true)
        let decision = session.fault(.peerLost)
        #expect(decision.action == .parentBehaviour)
        #expect(session.committedTokenIDs == [3])
    }
}
