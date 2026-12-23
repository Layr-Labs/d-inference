// Copyright © 2026 Eigen Labs.

import Foundation
import MLX
import MLXLMCommon
import Testing

@testable import ProviderCore

/// The order in which Qwen4 requests with images are prepared
/// (`ImagePromptsInTurn`), without a model.
@Suite("Image prompts in turn")
struct ImagePromptTurnsTests {
    private let clock = ContinuousClock()

    /// Whether the next turn starts by itself within 100 ms.
    private func isFree(_ turns: ImagePromptTurns) async throws -> Bool {
        let start = clock.now
        _ = try await turns.next(waitingAtMost: .milliseconds(100))
        return clock.now - start < .milliseconds(100)
    }

    @Test("a turn ends at its own request's first token")
    func firstToken() async throws {
        let turns = ImagePromptTurns()
        let turn = try await turns.next()
        turns.sawFirstToken(of: "a")
        turn.belongs(to: "a")
        let next = Task { try await turns.next(waitingAtMost: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(20))
        turns.sawFirstToken(of: "b")
        try await Task.sleep(for: .milliseconds(20))
        turns.sawFirstToken(of: "a")
        let start = clock.now
        let second = try await next.value
        #expect(clock.now - start < .seconds(10))

        // The request before it ends later and leaves the new turn alone.
        withExtendedLifetime(turn) {}
        turns.sawFirstToken(of: "a")
        #expect(try await !isFree(turns))
        withExtendedLifetime(second) {}
    }

    @Test("the media input the engine holds keeps the turn, and letting go of it ends the turn")
    func heldByTheMediaInput() async throws {
        let turns = ImagePromptTurns()
        var submission: EngineV2VisionPrefill.PreparedSubmission? = .init(
            promptTokens: [7, 990, 8], spans: [CBv2ImageSpan(tokenOffset: 1, length: 1)],
            embeddings: [MLXArray([Float(0)]).reshaped([1, 1])], mediaKind: .image)
        submission?.turn = try await turns.next()
        var input = submission?.multimodalInput()
        submission = nil
        #expect(try await !isFree(turns))
        #expect(input != nil)
        input = nil
        #expect(try await isFree(turns))
    }

    @Test("turns are taken in order, a cancelled request leaves the queue, and the wait is bounded")
    func orderAndBound() async throws {
        let turns = ImagePromptTurns()
        var turn: ImagePromptTurns.Turn? = try await turns.next()
        let cancelled = Task { try await turns.next(waitingAtMost: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(20))
        let last = Task { try await turns.next(waitingAtMost: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(turn != nil)
        let start = clock.now
        turn = nil
        turn = try await last.value
        #expect(clock.now - start < .seconds(10))

        let waited = clock.now
        let late = try await turns.next(waitingAtMost: .milliseconds(100))
        #expect(clock.now - waited >= .milliseconds(100))
        withExtendedLifetime((turn, late)) {}
        #expect(ImagePromptsInTurn.longestWait == .seconds(1))
    }
}
