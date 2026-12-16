import Testing
@testable import DarkbloomClusterStageServing

@Suite("Token commit and solo fallback")
struct StageFallbackTests {
    private func capacity(enabled: Bool = true, context: Int = 4096, replay: Bool = true) -> StageSoloFallbackCapacity {
        StageSoloFallbackCapacity(featureEnabled: enabled, maximumSoloContextTokens: context, canReplayColdPrefix: replay)
    }

    @Test func onlyCommittedTokensAreEmittedAndOrdinalsStayContiguous() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2, 3], outputCount: 3, capacity: capacity())
        try session.admit()
        try session.finishPrefill()
        #expect(try session.observePairedToken(ordinal: 0, token: 9, committed: false) == false)
        #expect(session.committedTokenIDs.isEmpty)
        #expect(try session.observePairedToken(ordinal: 0, token: 9, committed: true))
        #expect(session.committedTokenIDs == [9])
        #expect(throws: StageSessionError.self) {
            try session.observePairedToken(ordinal: 0, token: 9, committed: true)
        }
        #expect(throws: StageSessionError.self) {
            try session.observePairedToken(ordinal: 2, token: 4, committed: true)
        }
        #expect(try session.observePairedToken(ordinal: 1, token: 7, committed: true))
        #expect(session.state == .decoding)
        #expect(try session.observePairedToken(ordinal: 2, token: 5, committed: true))
        #expect(session.state == .finished)
        #expect(session.isClosed)
        #expect(session.committedTokenIDs == [9, 7, 5])
    }

    @Test func firstTokenCanCommitFromPrefillBeforeDecode() throws {
        var session = try StageServingSession(promptTokenIDs: [4, 5], outputCount: 2, capacity: capacity())
        try session.admit()
        #expect(try session.commitFirstToken(11))
        #expect(session.state == .decoding)
        #expect(try session.observePairedToken(ordinal: 1, token: 12, committed: true))
        #expect(session.state == .finished)
    }

    @Test func handoffFaultFallsBackAtCommittedFrontierAndContinuesSolo() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2, 3], outputCount: 5, capacity: capacity())
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 21, committed: true)
        try session.observePairedToken(ordinal: 1, token: 22, committed: true)
        #expect(try session.observePairedToken(ordinal: 2, token: 99, committed: false) == false)
        let failure = StageFailure.handoffStall(sequence: 4, waitedSeconds: 2.0)
        let decision = session.fault(failure)
        #expect(decision.action == .continueSolo(
            promptTokenIDs: [1, 2, 3], committedTokenIDs: [21, 22], remainingOutputs: 3, replayColdPrefix: true))
        #expect(decision.reason == failure)
        #expect(session.state == .fallbackSolo(reason: failure))
        #expect(throws: StageSessionError.self) {
            try session.observePairedToken(ordinal: 2, token: 23, committed: true)
        }
        try session.acceptSoloToken(101)
        try session.acceptSoloToken(102)
        #expect(session.state == .fallbackSolo(reason: failure))
        try session.acceptSoloToken(103)
        #expect(session.state == .finished)
        #expect(session.committedTokenIDs == [21, 22, 101, 102, 103])
        #expect(throws: StageSessionError.self) { try session.acceptSoloToken(104) }
        // Repeating the fault returns the same first decision.
        #expect(session.fault(failure).action == .failClosed(failure))
    }

    @Test func repeatedFaultAfterFailClosedReturnsSameDecision() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 3,
                                              capacity: capacity(context: 4))
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 8, committed: true)
        let fault = StageFailure.handoffCorrupt(sequence: 2)
        let first = session.fault(fault)
        let second = session.fault(fault)
        #expect(first.action == .failClosed(fault))
        #expect(first == second)
        #expect(session.committedTokenIDs == [8])
    }

    @Test func faultDuringFallbackFailsClosedAfterCommittedPrefix() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 4, capacity: capacity())
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 8, committed: true)
        _ = session.fault(.peerLost)
        try session.acceptSoloToken(9)
        let second = session.fault(.peerAbort(rank: 0))
        #expect(second.action == .failClosed(.peerAbort(rank: 0)))
        #expect(session.state == .failed(.peerAbort(rank: 0)))
        #expect(session.committedTokenIDs == [8, 9])
        #expect(throws: StageSessionError.self) { try session.acceptSoloToken(10) }
    }

    @Test func insufficientSoloCapacityOrNoColdReplayFailsClosed() throws {
        var tooLong = try StageServingSession(promptTokenIDs: [1, 2, 3], outputCount: 4,
                                              capacity: capacity(context: 6))
        try tooLong.admit()
        try tooLong.finishPrefill()
        try tooLong.observePairedToken(ordinal: 0, token: 5, committed: true)
        let refused = tooLong.fault(.deadlineExceeded)
        #expect(refused.action == .failClosed(.deadlineExceeded))
        #expect(tooLong.state == .failed(.deadlineExceeded))
        #expect(tooLong.committedTokenIDs == [5])
        #expect(throws: StageSessionError.self) { try tooLong.acceptSoloToken(6) }

        var noReplay = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 2,
                                               capacity: capacity(replay: false))
        try noReplay.admit()
        let refusedReplay = noReplay.fault(.handoffOffsetOrOrder(sequence: 1))
        #expect(refusedReplay.action == .failClosed(.handoffOffsetOrOrder(sequence: 1)))
    }

    @Test func rollbackSwitchOffKeepsParentBehaviour() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 3, capacity: capacity(enabled: false))
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 8, committed: true)
        let decision = session.fault(.handoffStall(sequence: 1, waitedSeconds: 3))
        #expect(decision.action == .parentBehaviour)
        #expect(session.state == .failed(.handoffStall(sequence: 1, waitedSeconds: 3)))
        #expect(session.committedTokenIDs == [8])
        #expect(throws: StageSessionError.self) { try session.acceptSoloToken(9) }
    }

    @Test func cancelIsIdempotentAndRefusesFurtherTokens() throws {
        var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 4, capacity: capacity())
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 8, committed: true)
        session.cancel()
        session.cancel()
        #expect(session.state == .cancelled)
        #expect(session.isClosed)
        #expect(throws: StageSessionError.self) {
            try session.observePairedToken(ordinal: 1, token: 9, committed: true)
        }
        #expect(session.committedTokenIDs == [8])
    }

    @Test func invalidSessionsAreRefused() {
        #expect(throws: StageSessionError.self) {
            _ = try StageServingSession(promptTokenIDs: [], outputCount: 1, capacity: capacity())
        }
        #expect(throws: StageSessionError.self) {
            _ = try StageServingSession(promptTokenIDs: [1], outputCount: 0, capacity: capacity())
        }
    }
}
