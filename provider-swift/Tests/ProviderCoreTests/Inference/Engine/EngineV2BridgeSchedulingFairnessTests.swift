import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Fake engine that records submissions, keeps per-request event streams and can refuse a prompt length.
private final class FairnessEngine: CBv2Engine, @unchecked Sendable {
    enum Failure: Error { case refused }

    struct Submission: Sendable, Equatable {
        let id: CBv2RequestID
        let promptTokens: Int
        let priority: Int
        let maxTokens: Int
    }

    private let lock = NSLock()
    private var storedSubmissions: [Submission] = []
    private var continuations: [CBv2RequestID: AsyncStream<CBv2Event>.Continuation] = [:]
    private var failingPromptLengths: Set<Int> = []
    private var cancelled: [CBv2RequestID] = []

    func failSubmissions(promptTokens: Int) {
        lock.withLock { failingPromptLengths.insert(promptTokens) }
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        let fails = lock.withLock { () -> Bool in
            storedSubmissions.append(Submission(
                id: request.id, promptTokens: request.promptTokens.count,
                priority: request.priority, maxTokens: request.maxTokens))
            guard !failingPromptLengths.contains(request.promptTokens.count) else { return true }
            continuations[request.id] = continuation
            return false
        }
        if fails { throw Failure.refused }
        return stream
    }

    func submit(
        _ request: CBv2Request, firstTokenDeadline: CBv2FirstTokenDeadlineAdmission
    ) async throws -> CBv2FirstTokenDeadlineResult {
        .admitted(
            stream: try submit(request), projectedWork: .unbounded(),
            admittedAt: .now, retirement: CBv2RequestRetirement(waitUntilRetired: {}))
    }

    var submissions: [Submission] { lock.withLock { storedSubmissions } }
    var cancelledIDs: [CBv2RequestID] { lock.withLock { cancelled } }

    func emitFirstToken(promptTokens: Int, tokens: [Int] = [11]) {
        let continuation = lock.withLock {
            storedSubmissions.last(where: { $0.promptTokens == promptTokens }).flatMap { continuations[$0.id] }
        }
        continuation?.yield(.delta(text: "t", tokens: tokens, logprobs: nil))
    }

    func emitFinished(promptTokens: Int, completionTokens: Int = 1) {
        let entry = lock.withLock {
            storedSubmissions.last(where: { $0.promptTokens == promptTokens })
                .flatMap { submission in continuations[submission.id].map { (submission.id, $0) } }
        }
        guard let entry else { return }
        entry.1.yield(.finished(
            reason: .cancelled,
            usage: CBv2Usage(promptTokens: promptTokens, completionTokens: completionTokens)))
        entry.1.finish()
        lock.withLock { _ = continuations.removeValue(forKey: entry.0) }
    }

    func cancel(_ id: CBv2RequestID) {
        lock.withLock { cancelled.append(id) }
    }

    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: submissions.count, waitingRequests: 0,
            kvBytesInUse: 0, kvBytesCapacity: 1 << 20, activeTokens: 0, stepsExecuted: 1)
    }

    func updateKVBytesCapacity(_ bytes: Int) {}
    func shutdown() async {}
}

private func makeFairnessBridge(
    _ engine: FairnessEngine, configuration: ProviderSchedulingFairness.Configuration?
) async -> EngineV2Bridge {
    let bridge = EngineV2Bridge(
        engine: engine, modelId: "fake-model",
        tokenizer: TokenizerHandle(StubBridgeTokenizer()), eosTokenIds: [])
    await bridge._testSetSchedulingFairness(configuration)
    return bridge
}

private func submitFairnessRequest(
    _ bridge: EngineV2Bridge, requestId: String, promptTokens: Int,
    profile: RequestProfileBuilder? = nil, deadline: FirstContentDeadline? = nil
) async throws -> AsyncStream<GenerationEvent> {
    try await bridge.submitTokenized(
        promptTokens: Array(repeating: 7, count: promptTokens),
        request: ChatCompletionRequest(
            model: "fake-model",
            messages: [ChatMessage(role: "user", content: "hi")]),
        requestId: requestId,
        firstContentDeadline: deadline,
        profile: profile)
}

private func waitUntilFairness(
    timeout: Duration = .seconds(5), _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

@Suite("EngineV2Bridge provider scheduling fairness gate")
struct EngineV2BridgeSchedulingFairnessTests {
    static let gate = ProviderSchedulingFairness.Configuration(
        shortPromptTokens: 4, longPromptTokens: 8, maxConcurrentLongPrefills: 1)

    @Test("switch off submits every request immediately and keeps no fairness state")
    func switchOffIsParentPath() async throws {
        let engine = FairnessEngine()
        let bridge = await makeFairnessBridge(engine, configuration: nil)

        for (id, tokens) in [("req-a", 9), ("req-b", 10), ("req-c", 11)] {
            _ = try await submitFairnessRequest(bridge, requestId: id, promptTokens: tokens)
        }
        #expect(engine.submissions.map(\.promptTokens) == [9, 10, 11])
        #expect(await bridge._testSchedulingFairnessCounters() == nil)
        #expect(await bridge._testSchedulingFairnessWaitingIDs().isEmpty)
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills().isEmpty)
    }

    @Test("one long prefill holds the lane, interactive bypasses, and first token promotes the FIFO waiter")
    func firstTokenPromotesNextLongPrefill() async throws {
        let engine = FairnessEngine()
        let bridge = await makeFairnessBridge(engine, configuration: Self.gate)

        let first = Task { try await submitFairnessRequest(bridge, requestId: "req-long-a", promptTokens: 9) }
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9] })
        let second = Task { try await submitFairnessRequest(bridge, requestId: "req-long-b", promptTokens: 10) }
        #expect(await waitUntilFairness {
            await bridge._testSchedulingFairnessWaitingIDs() == ["req-long-b"]
        })
        #expect(engine.submissions.map(\.promptTokens) == [9])

        _ = try await submitFairnessRequest(bridge, requestId: "req-short", promptTokens: 2)
        _ = try await submitFairnessRequest(bridge, requestId: "req-standard", promptTokens: 6)
        #expect(engine.submissions.map(\.promptTokens) == [9, 2, 6])
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-long-a"])

        engine.emitFirstToken(promptTokens: 9)
        #expect(await waitUntilFairness {
            engine.submissions.map(\.promptTokens) == [9, 2, 6, 10]
        })
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-long-b"])
        #expect(await bridge._testSchedulingFairnessWaitingIDs().isEmpty)
        let counters = try #require(await bridge._testSchedulingFairnessCounters())
        #expect(counters.admittedLong == 1)
        #expect(counters.promotedLong == 1)
        #expect(counters.completedLong == 1)
        #expect(counters.bypassedInteractive == 1)
        #expect(counters.bypassedStandard == 1)

        _ = try await first.value
        _ = try await second.value
        engine.emitFinished(promptTokens: 9)
        engine.emitFinished(promptTokens: 10)
        engine.emitFinished(promptTokens: 2)
        engine.emitFinished(promptTokens: 6)
    }

    @Test("finishing before the first token releases the long-prefill permit")
    func terminalBeforeFirstTokenReleasesPermit() async throws {
        let engine = FairnessEngine()
        let bridge = await makeFairnessBridge(engine, configuration: Self.gate)

        let first = Task { try await submitFairnessRequest(bridge, requestId: "req-a", promptTokens: 9) }
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9] })
        let second = Task { try await submitFairnessRequest(bridge, requestId: "req-b", promptTokens: 10) }
        #expect(await waitUntilFairness {
            await bridge._testSchedulingFairnessWaitingIDs() == ["req-b"]
        })

        engine.emitFinished(promptTokens: 9, completionTokens: 0)
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9, 10] })
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-b"])
        _ = try await first.value
        _ = try await second.value
        engine.emitFinished(promptTokens: 10)
    }

    @Test("bridge cancellation wakes a queued waiter and clears its pending profile")
    func cancelQueuedWaiter() async throws {
        let engine = FairnessEngine()
        let bridge = await makeFairnessBridge(engine, configuration: Self.gate)
        let first = Task { try await submitFairnessRequest(bridge, requestId: "req-a", promptTokens: 9) }
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9] })

        let profile = RequestProfileBuilder()
        let queued = Task {
            try await submitFairnessRequest(
                bridge, requestId: "req-b", promptTokens: 10, profile: profile)
        }
        #expect(await waitUntilFairness {
            await bridge._testSchedulingFairnessWaitingIDs() == ["req-b"]
        })

        let owned = await bridge.cancelIfOwned(requestId: "coordinator-b", profile: profile)
        #expect(owned)
        do {
            _ = try await queued.value
            Issue.record("queued long request was not cancelled")
        } catch is CancellationError {
            // Expected: the gate wakes with cancellation and never submits to the engine.
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(engine.submissions.map(\.promptTokens) == [9])
        #expect(await bridge._testSchedulingFairnessWaitingIDs().isEmpty)
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-a"])
        let counters = try #require(await bridge._testSchedulingFairnessCounters())
        #expect(counters.cancelledQueued == 1)
        #expect(counters.queuedLong == 1)
        #expect(await bridge._testPendingProfileCount() == 0)
        #expect(await bridge._testPendingSubmissionCount() == 0)
        _ = try await first.value
        engine.emitFinished(promptTokens: 9)
    }

    @Test("an engine refusal releases the permit and promotes the next queued long prompt")
    func refusedPromotedSubmissionPromotesNextWaiter() async throws {
        let engine = FairnessEngine()
        engine.failSubmissions(promptTokens: 10)
        let bridge = await makeFairnessBridge(engine, configuration: Self.gate)

        let first = Task { try await submitFairnessRequest(bridge, requestId: "req-a", promptTokens: 9) }
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9] })
        let second = Task { try await submitFairnessRequest(bridge, requestId: "req-b", promptTokens: 10) }
        #expect(await waitUntilFairness {
            await bridge._testSchedulingFairnessWaitingIDs() == ["req-b"]
        })
        let third = Task { try await submitFairnessRequest(bridge, requestId: "req-c", promptTokens: 11) }
        #expect(await waitUntilFairness {
            await bridge._testSchedulingFairnessWaitingIDs() == ["req-b", "req-c"]
        })

        engine.emitFirstToken(promptTokens: 9)
        #expect(await waitUntilFairness {
            engine.submissions.map(\.promptTokens) == [9, 10, 11]
        })
        #expect(await waitUntilFairness { await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-c"] })
        #expect(await bridge._testSchedulingFairnessWaitingIDs().isEmpty)
        let counters = try #require(await bridge._testSchedulingFairnessCounters())
        #expect(counters.promotedLong == 2)
        #expect(counters.completedLong == 2)

        _ = try await first.value
        _ = try await second.value
        _ = try await third.value
        engine.emitFinished(promptTokens: 9)
        engine.emitFinished(promptTokens: 11)
    }

    @Test("a queued long prompt wakes with the deadline failure when its first-content budget elapses")
    func queuedDeadlineExpiry() async throws {
        let engine = FairnessEngine()
        let bridge = await makeFairnessBridge(engine, configuration: Self.gate)
        let first = Task { try await submitFairnessRequest(bridge, requestId: "req-a", promptTokens: 9) }
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9] })

        let deadline = FirstContentDeadline(relativeBudgetMilliseconds: 60)
        let queued = Task {
            try await submitFairnessRequest(
                bridge, requestId: "req-deadline", promptTokens: 10, deadline: deadline)
        }
        #expect(await waitUntilFairness {
            await bridge._testSchedulingFairnessWaitingIDs() == ["req-deadline"]
        })
        do {
            _ = try await queued.value
            Issue.record("queued deadline request was not refused")
        } catch let failure as PreContentDeadlineFailure {
            #expect(failure == .deadlineUnreachable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(engine.submissions.map(\.promptTokens) == [9])
        #expect(await bridge._testSchedulingFairnessWaitingIDs().isEmpty)
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-a"])
        let counters = try #require(await bridge._testSchedulingFairnessCounters())
        #expect(counters.cancelledQueued == 1)
        #expect(await bridge._testPendingProfileCount() == 0)
        _ = try await first.value
        engine.emitFinished(promptTokens: 9)
    }

    @Test("a loop-exit continuation priority bypasses the gate")
    func continuationPriorityBypassesGate() async throws {
        let engine = FairnessEngine()
        let bridge = await makeFairnessBridge(engine, configuration: Self.gate)
        let first = Task { try await submitFairnessRequest(bridge, requestId: "req-a", promptTokens: 9) }
        #expect(await waitUntilFairness { engine.submissions.map(\.promptTokens) == [9] })

        _ = try await EngineAdmissionPriority.$current.withValue(1) {
            try await submitFairnessRequest(bridge, requestId: "req-continuation", promptTokens: 12)
        }
        #expect(engine.submissions.map(\.promptTokens) == [9, 12])
        #expect(engine.submissions.map(\.priority) == [0, 1])
        #expect(await bridge._testSchedulingFairnessActiveLongPrefills() == ["req-a"])
        #expect(await bridge._testSchedulingFairnessWaitingIDs().isEmpty)

        _ = try await first.value
        engine.emitFinished(promptTokens: 9)
        engine.emitFinished(promptTokens: 12)
    }
}
