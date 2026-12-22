// Copyright © 2026 Eigen Labs.
//
// WS-H (provider bridge) unit tests — live-isolated style: a scripted
// in-process `CBv2Engine` stub emitting canned streams; no network, no
// models, no prod anything.
//
//   * Translation: OpenAI-style request → CBv2Request field-by-field
//     (params, stops, maxTokens defaulting, logit_bias id parsing).
//   * Event → stream framing: fixture-compare against the recorded legacy
//     `BatchScheduler+EngineBridge` shape (chunks → single info → finish;
//     abort usage-before-error; teardown sentinel).
//   * Error mapping: capacityExhausted → the retryable capacity error
//     class (`.tokenBudgetExhausted` → 429/503), backendIneligible →
//     non-retryable.
//   * Config gating: flag off → legacy; flag on + non-allowlisted model →
//     legacy; init failure → fallback + telemetry event.
//   * Cancellation: provider request-id → `CBv2Engine.cancel` with the
//     minted engine id, incl. the `EngineV2Runtime` fan-out the
//     ProviderLoop hook uses.
//   * Capacity: CBv2CapacitySnapshot → BackendSlotCapacity field mapping
//     (truthful bytes-derived budgets, wedge counters).

import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

// MARK: - Scripted CBv2Engine stub

/// In-process scripted engine. Thread-safe via NSLock so the bridge actor
/// and the test can both touch it.
private final class ScriptedCBv2Engine: CBv2Engine, @unchecked Sendable {
    enum Script {
        /// Throw from `submit` (admission failure).
        case throwOnSubmit(any Error)
        /// Yield these events, then finish the stream. Include a
        /// `.finished` event for a normal terminal; omit it to simulate an
        /// engine teardown mid-request.
        case stream([CBv2Event])
        /// The test drives the event continuation by hand.
        case manual
    }

    private let lock = NSLock()
    private var script: Script
    private var _submitted: [CBv2Request] = []
    private var _cancelled: [CBv2RequestID] = []
    private var _shutdownCalls = 0
    private let residentCandidate: CBv2ResidentPrefixCandidate?
    private var _residentCandidateRequests: [CBv2Request] = []
    /// ALL manual continuations, in submit order — retained so an earlier
    /// request's event stream is not torn down (continuation deinit ⇒
    /// stream finish) when a later manual submit arrives.
    private var _manualContinuations: [AsyncStream<CBv2Event>.Continuation] = []
    var capacitySnapshot: CBv2CapacitySnapshot

    init(
        script: Script,
        capacity: CBv2CapacitySnapshot = CBv2CapacitySnapshot(
            activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
            kvBytesCapacity: 0, activeTokens: 0
        ),
        residentCandidate: CBv2ResidentPrefixCandidate? = nil
    ) {
        self.script = script
        self.capacitySnapshot = capacity
        self.residentCandidate = residentCandidate
    }

    var submitted: [CBv2Request] { lock.withLock { _submitted } }
    var cancelled: [CBv2RequestID] { lock.withLock { _cancelled } }
    var shutdownCalls: Int { lock.withLock { _shutdownCalls } }
    var residentCandidateRequests: [CBv2Request] {
        lock.withLock { _residentCandidateRequests }
    }
    var manualContinuation: AsyncStream<CBv2Event>.Continuation? {
        lock.withLock { _manualContinuations.last }
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let script = lock.withLock { () -> Script in
            _submitted.append(request)
            return self.script
        }
        switch script {
        case .throwOnSubmit(let error):
            throw error
        case .stream(let events):
            let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
            return stream
        case .manual:
            let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
            lock.withLock { _manualContinuations.append(continuation) }
            return stream
        }
    }

    func cancel(_ id: CBv2RequestID) {
        lock.withLock { _cancelled.append(id) }
    }

    func residentPrefixCandidate(
        for request: CBv2Request
    ) -> CBv2ResidentPrefixCandidate? {
        lock.withLock {
            _residentCandidateRequests.append(request)
            return residentCandidate
        }
    }

    func capacity() -> CBv2CapacitySnapshot {
        lock.withLock { capacitySnapshot }
    }

    func updateKVBytesCapacity(_ bytes: Int) {
        lock.withLock {
            capacitySnapshot.kvBytesCapacity = max(0, bytes)
            if capacitySnapshot.pagedStorage != nil {
                capacitySnapshot.kvBytesBackendCapacity = max(0, bytes)
                capacitySnapshot.pagedStorage?.grantBytes = max(0, bytes)
            }
        }
    }

    func shutdown() async {
        lock.withLock { _shutdownCalls += 1 }
    }
}

// MARK: - Stub tokenizer

/// Fixed-output tokenizer: `applyChatTemplate` always yields
/// `templateTokens`; EOS resolves via the token table.
private struct StubTokenizer: MLXLMCommon.Tokenizer {
    var templateTokens: [Int] = [1, 2, 3, 4, 5]
    var tokenTable: [String: Int] = ["</s>": 2, "<|eot|>": 7]
    var eosTokenString: String? = "</s>"
    var failTemplate = false
    /// Text for chosen ids; every other id decodes as "t<id>".
    var decodeTable: [Int: String] = [:]

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        Array(repeating: 0, count: text.count)
    }
    /// Deterministic per-id text ("t<id>") so logprob-entry conversion
    /// (token string + UTF-8 bytes) is assertable.
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { decodeTable[$0] ?? "t\($0)" }.joined()
    }
    func convertTokenToId(_ token: String) -> Int? { tokenTable[token] }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { eosTokenString }
    var unknownToken: String? { nil }

    struct TemplateError: Error {}

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        if failTemplate { throw TemplateError() }
        return templateTokens
    }
}

// MARK: - Telemetry capture

private final class TelemetrySink: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [TelemetryEvent] = []
    var events: [TelemetryEvent] { lock.withLock { _events } }
    func callback() -> @Sendable (TelemetryEvent) -> Void {
        { [weak self] event in
            guard let self else { return }
            self.lock.withLock { self._events.append(event) }
        }
    }
}

// MARK: - Stream recording (fixture comparison shape)

/// Normalized event shape for fixture comparison. TPS is wall-clock
/// dependent so it is recorded separately, not part of the fixture.
private enum RecordedEvent: Equatable, CustomStringConvertible {
    case chunk(String)
    case logprobs([SSETokenLogprob])
    case info(prompt: Int, completion: Int)
    case error(String)
    case terminal(cause: InferenceTerminalCause, prompt: Int, completion: Int)

    var description: String {
        switch self {
        case .logprobs(let entries): return "logprobs(count: \(entries.count))"
        case .chunk(let s): return "chunk(\(s))"
        case .info(let p, let c): return "info(\(p),\(c))"
        case .error(let m): return "error(\(m))"
        case .terminal(let cause, let p, let c):
            return "terminal(\(cause.rawValue),\(p),\(c))"
        }
    }
}

private func record(
    _ stream: AsyncStream<GenerationEvent>
) async -> (events: [RecordedEvent], tps: [Double]) {
    var events: [RecordedEvent] = []
    var tps: [Double] = []
    for await event in stream {
        switch event {
        case .logprobs(let entries): events.append(.logprobs(entries))
        case .chunk(let text):
            events.append(.chunk(text))
        case .info(let prompt, let completion, let tokensPerSecond, _):
            events.append(.info(prompt: prompt, completion: completion))
            tps.append(tokensPerSecond)
        case .error(let message):
            events.append(.error(message))
        case .terminal(let cause, _, let prompt, let completion):
            events.append(.terminal(cause: cause, prompt: prompt, completion: completion))
        }
    }
    return (events, tps)
}

private func blockingWait(_ semaphore: DispatchSemaphore, seconds: Double) -> Bool {
    semaphore.wait(timeout: .now() + seconds) == .success
}

private func waitForBudgetRelease(
    _ budget: GlobalKVCacheBudget,
    timeout: Duration = .seconds(1)
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while await budget.outstandingReservedBytes() != 0 {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

// MARK: - Shared builders

/// Real engine/cache lifetime with tiny deterministic tensors. The first
/// forward waits until submit has returned, so publication cannot race the
/// assertion that the pump still owns its receipt.
private final class PumpReceiptModel: CBv2RecurrentSteppableModel,
    CBv2CompleteCheckpointKVTypeProviding
{
    let kinds = [CBv2LayerKind(
        attention: .full, headDim: 64, kvHeads: 1, queryHeads: 1, modelLayerIndex: 0)]
    let cbv2Capabilities = CBv2ModelCapabilities(
        supportsPrefixReuse: false, supportsRecurrentCheckpointReuse: true,
        supportsPagedKV: false, supportsCompiledDecode: false,
        supportsPackedPrefill: false, supportsMTP: false)
    let cbv2CompleteCheckpointKVDTypes: [DType]? = [.float32]
    let recurrentStateSpec: CBv2RecurrentStateSpec? = .init(layers: [.init(
        modelLayerIndex: 1, convShape: [1, 2, 2], convDType: .float32,
        ssmShape: [1, 2, 2, 2], ssmDType: .float32)])
    private let gate = DispatchSemaphore(value: 0)
    private var firstForward = true

    func allowForward() { gate.signal() }

    func forward(tokens: MLXArray, caches: [CBv2AttendingLayerCache]) -> MLXArray {
        preconditionFailure("fixture requires the real request-owned recurrent path")
    }

    func forward(
        tokens: MLXArray, caches: [CBv2AttendingLayerCache],
        recurrentState: [CBv2RecurrentStateEvaluation]
    ) -> MLXArray {
        if firstForward {
            firstForward = false
            _ = gate.wait(timeout: .now() + 10)
        }
        let batch = tokens.dim(0), length = tokens.dim(1)
        let kv = MLXArray.ones([batch, 1, length, 64], dtype: .float32)
        for cache in caches {
            _ = cache.updateAndAttend(queries: kv, keys: kv, values: kv, scale: 0.125, sinks: nil)
        }
        for evaluation in recurrentState {
            let previous = evaluation.inputState(modelLayerIndex: 1)
            try! evaluation.stage(
                modelLayerIndex: 1,
                conv: (previous?.conv ?? MLXArray.zeros([1, 2, 2])) + Float(length),
                ssm: (previous?.ssm ?? MLXArray.zeros([1, 2, 2, 2])) + Float(length))
        }
        return broadcast(
            MLXArray([Float(0), 0, 0, 0, 0, 1, 0, 0]).reshaped([1, 1, 8]),
            to: [batch, length, 8])
    }
}

@Suite("Bridge complete-checkpoint pump ownership", .serialized)
private struct EngineV2BridgePumpReceiptTests {
    private func engine(model: PumpReceiptModel, store: SSDHybridCheckpointStore) -> EngineV2 {
        EngineV2(
            model: model, layerKinds: model.kinds,
            backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: 128 << 20)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: model.kinds),
            schedulerConfig: .init(
                maxConcurrentRequests: 1, maxBatchedTokensPerStep: 256,
                prefillChunkSize: 256, maxWaiting: 4, enablePrefixCache: true),
            completePrefixCache: store)
    }

    @Test("successful submit retains its receipt until asynchronous durable publication")
    func readyAfterSubmitReturns() async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let store = try fixture.makeStore(useGlobalBudget: false)
        let model = PumpReceiptModel()
        defer { model.allowForward() }
        let owned = engine(model: model, store: store)
        let bridge = makeBridge(
            engine: owned, modelId: "fixture-model", ssdHybridCheckpointStore: store)
        let received = ReceiptNonceBox()
        let stream = await bridge.submitTokenized(
            promptTokens: fixture.tokens, request: makeRequest(maxTokens: 1),
            requestId: "receipt-pump-success", cacheScope: "tenant-a",
            usageSignal: EngineV2RequestUsageSignal(onCacheReady: {
                received.append(nonce: "durable", result: $0)
            }))
        // Regression: the old successful-return defer removed this receipt,
        // even though no engine terminal or durable publication happened yet.
        #expect(store.lock.withLock { store.readyReceipts.count } == 1)
        #expect(received.snapshot.isEmpty)
        model.allowForward()
        _ = await record(stream)
        #expect(store.stats().filesWritten > 0)
        #expect(await received.waitForCount(1))
        #expect(received.snapshot == ["durable:512"])
        #expect(store.lock.withLock { store.readyReceipts.isEmpty })
        #expect(store.stats().stagedBytesInUse == 0)
        await bridge.shutdown()
    }

    @Test("cancellation transfers receipt cleanup to the pump without publishing a donor")
    func cancelAfterSubmitRetiresReceipt() async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let store = try fixture.makeStore(useGlobalBudget: false)
        let model = PumpReceiptModel()
        defer { model.allowForward() }
        let owned = engine(model: model, store: store)
        let bridge = makeBridge(
            engine: owned, modelId: "fixture-model", ssdHybridCheckpointStore: store)
        let received = ReceiptNonceBox()
        let stream = await bridge.submitTokenized(
            promptTokens: fixture.tokens, request: makeRequest(maxTokens: 8),
            requestId: "receipt-pump-cancel", cacheScope: "tenant-a",
            usageSignal: EngineV2RequestUsageSignal(onCacheReady: {
                received.append(nonce: "cancelled", result: $0)
            }))
        #expect(store.lock.withLock { store.readyReceipts.count } == 1)
        await bridge.cancel(requestId: "receipt-pump-cancel")
        model.allowForward()
        _ = await record(stream)
        #expect(received.snapshot.isEmpty)
        #expect(store.lock.withLock { store.readyReceipts.isEmpty })
        #expect(store.stats().stagedBytesInUse == 0)
        await bridge.shutdown()
    }

    @Test("a coordinator hint of 0 reaches the store through the receipt and skips the write")
    func novelDemandHintSkipsDonation() async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let store = try fixture.makeStore(useGlobalBudget: false, donationRecorder: outcomes)
        let model = PumpReceiptModel()
        defer { model.allowForward() }
        let owned = engine(model: model, store: store)
        let bridge = makeBridge(
            engine: owned, modelId: "fixture-model", ssdHybridCheckpointStore: store)
        let received = ReceiptNonceBox()
        let stream = await bridge.submitTokenized(
            promptTokens: fixture.tokens, request: makeRequest(maxTokens: 1),
            requestId: "receipt-pump-novel", cacheScope: "tenant-a",
            usageSignal: EngineV2RequestUsageSignal(onCacheReady: {
                received.append(nonce: "durable", result: $0)
            }),
            donationDemand: .init(repeatedPrefixTokens: 0))
        #expect(store.donationDemandHints.count == 1)
        model.allowForward()
        _ = await record(stream)
        await store.waitForWritesForTesting()
        #expect(store.stats().filesWritten == 0)
        // Capture publishes the first and latest endpoints, so one request can
        // settle skipped_novel more than once; none may settle donated.
        let settled = outcomes.snapshot()
        #expect(settled.contains { $0.outcome == .skippedNovel && $0.count >= 1 }, "outcomes: \(settled)")
        #expect(!settled.contains { $0.outcome == .donated }, "outcomes: \(settled)")
        #expect(received.snapshot.isEmpty)
        #expect(store.donationDemandHints.count == 0)
        #expect(store.lock.withLock { store.readyReceipts.isEmpty })
        #expect(store.stats().stagedBytesInUse == 0)
        await bridge.shutdown()
    }

    @Test("a coordinator hint at the floor writes and publishes the ready receipt")
    func repeatedDemandHintDonates() async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let outcomes = PrefixCacheDonationTelemetry()
        let store = try fixture.makeStore(useGlobalBudget: false, donationRecorder: outcomes)
        let model = PumpReceiptModel()
        defer { model.allowForward() }
        let owned = engine(model: model, store: store)
        let bridge = makeBridge(
            engine: owned, modelId: "fixture-model", ssdHybridCheckpointStore: store)
        let received = ReceiptNonceBox()
        let stream = await bridge.submitTokenized(
            promptTokens: fixture.tokens, request: makeRequest(maxTokens: 1),
            requestId: "receipt-pump-repeat", cacheScope: "tenant-a",
            usageSignal: EngineV2RequestUsageSignal(onCacheReady: {
                received.append(nonce: "durable", result: $0)
            }),
            donationDemand: .init(repeatedPrefixTokens: 256))
        model.allowForward()
        _ = await record(stream)
        #expect(store.stats().filesWritten > 0)
        #expect(await received.waitForCount(1))
        #expect(received.snapshot == ["durable:512"])
        #expect(outcomes.snapshot().contains { $0.outcome == .donated })
        #expect(!outcomes.snapshot().contains { $0.outcome == .skippedNovel })
        #expect(store.donationDemandHints.count == 0)
        await bridge.shutdown()
    }

    @Test("an early terminal answers before the durable write and holds capacity until it retires")
    func earlyTerminalHoldsCapacityUntilPublication() async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let store = try fixture.makeStore(useGlobalBudget: false)
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        store.lock.withLock {
            store.beforeWriteIndexForTesting = { _, durable in
                guard !durable else { return }
                entered.signal()
                _ = resume.wait(timeout: .now() + 10)
            }
        }
        let model = PumpReceiptModel()
        defer {
            model.allowForward()
            for _ in 0 ..< 8 { resume.signal() }
        }
        let budget = TestBudgets.ample()
        let owned = engine(model: model, store: store)
        let bridge = makeBridge(
            engine: owned, modelId: "fixture-model", kvBytesPerToken: 64, kvBudget: budget,
            ssdHybridCheckpointStore: store, terminalBeforeCheckpointPublication: true)
        let received = ReceiptNonceBox()
        let stream = await bridge.submitTokenized(
            promptTokens: fixture.tokens, request: makeRequest(maxTokens: 1),
            requestId: "early-terminal", cacheScope: "tenant-a",
            usageSignal: EngineV2RequestUsageSignal(onCacheReady: {
                received.append(nonce: "durable", result: $0)
            }),
            donationDemand: .init(repeatedPrefixTokens: 256))
        model.allowForward()
        // With the early terminal off this returns only after the blocked write times out.
        let recorded = await record(stream)
        #expect(recorded.events.contains { if case .info = $0 { true } else { false } })
        let writing = await Task.detached { blockingWait(entered, seconds: 10) }.value
        #expect(writing)
        #expect(store.stats().filesWritten == 0)
        #expect(received.snapshot.isEmpty)
        // The answer is out, but the KV reservation and the pump still wait
        // for the engine to retire the donor.
        #expect(await budget.outstandingReservedBytes() > 0)
        #expect(await bridge._testLivePumpCount() == 1)
        #expect(await bridge._testPendingSubmissionCount() == 1)
        for _ in 0 ..< 8 { resume.signal() }
        await store.waitForWritesForTesting()
        #expect(store.stats().filesWritten > 0)
        #expect(await received.waitForCount(1))
        #expect(received.snapshot == ["durable:512"])
        #expect(await waitForBudgetRelease(budget, timeout: .seconds(10)))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while await bridge._testLivePumpCount() > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await bridge._testLivePumpCount() == 0)
        #expect(await bridge._testPendingSubmissionCount() == 0)
        #expect(store.stats().stagedBytesInUse == 0)
        await bridge.shutdown()
    }

    /// Off, a seeded request reuses its engine ID, which stays fenced until the
    /// checkpoint is published, so its terminal follows the write.
    @Test("a seeded donor answers before its checkpoint write, and after it with the early terminal off",
        arguments: [true, false])
    func seededDonorAnswersBeforeItsWrite(early: Bool) async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let store = try fixture.makeStore(useGlobalBudget: false)
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        store.lock.withLock {
            store.beforeWriteIndexForTesting = { _, durable in
                guard !durable else { return }
                entered.signal()
                _ = resume.wait(timeout: .now() + 10)
            }
        }
        let model = PumpReceiptModel()
        defer {
            model.allowForward()
            for _ in 0 ..< 8 { resume.signal() }
        }
        let owned = engine(model: model, store: store)
        let bridge = makeBridge(
            engine: owned, modelId: "fixture-model", ssdHybridCheckpointStore: store,
            terminalBeforeCheckpointPublication: early)
        let stream = await bridge.submitTokenized(
            promptTokens: fixture.tokens, request: makeRequest(maxTokens: 1, seed: 7),
            requestId: "seeded-donor", cacheScope: "tenant-a",
            donationDemand: .init(repeatedPrefixTokens: 256))
        let finished = DispatchSemaphore(value: 0)
        let collection = Task {
            let recorded = await record(stream)
            finished.signal()
            return recorded
        }
        model.allowForward()
        let writing = await Task.detached { blockingWait(entered, seconds: 10) }.value
        #expect(writing)
        let answered = await Task.detached { blockingWait(finished, seconds: early ? 5 : 0.5) }.value
        #expect(answered == early)
        #expect(store.stats().filesWritten == 0)
        for _ in 0 ..< 8 { resume.signal() }
        let recorded = await collection.value
        #expect(recorded.events.contains { if case .info = $0 { true } else { false } })
        await store.waitForWritesForTesting()
        #expect(store.stats().filesWritten > 0)
        await bridge.shutdown()
    }

    @Test("a first-sight donor answers before its speculative write; a seeded one is admitted none")
    func firstSightDonorWritesAfterAnsweringUnlessSeeded() async throws {
        for seed in [nil, 7] as [UInt64?] {
            let fixture = try SSDHybridCheckpointTestFixture()
            defer { fixture.remove() }
            let outcomes = PrefixCacheDonationTelemetry()
            let store = try fixture.makeStore(useGlobalBudget: false, donationRecorder: outcomes)
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            store.lock.withLock {
                store.beforeWriteIndexForTesting = { _, durable in
                    guard !durable else { return }
                    entered.signal()
                    _ = resume.wait(timeout: .now() + 10)
                }
            }
            let model = PumpReceiptModel()
            defer {
                model.allowForward()
                for _ in 0 ..< 8 { resume.signal() }
            }
            // The opt-in stays off: the first-sight admission alone moves the terminal.
            let bridge = makeBridge(
                engine: engine(model: model, store: store), modelId: "fixture-model",
                ssdHybridCheckpointStore: store)
            let stream = await bridge.submitTokenized(
                promptTokens: fixture.tokens, request: makeRequest(maxTokens: 1, seed: seed),
                requestId: "first-sight-donor", cacheScope: "session-a",
                donationDemand: .init(repeatedPrefixTokens: 0, firstSightTokens: fixture.tokens.count))
            let finished = DispatchSemaphore(value: 0)
            let collection = Task {
                let recorded = await record(stream)
                finished.signal()
                return recorded
            }
            model.allowForward()
            if seed == nil {
                let writing = await Task.detached { blockingWait(entered, seconds: 10) }.value
                #expect(writing)
                let answered = await Task.detached { blockingWait(finished, seconds: 5) }.value
                #expect(answered, "a first-sight donor waited for its speculative write")
                #expect(store.stats().filesWritten == 0)
                for _ in 0 ..< 8 { resume.signal() }
            }
            _ = await collection.value
            await store.waitForWritesForTesting()
            let stats = store.stats()
            if seed == nil {
                #expect(stats.speculativeFilesWritten > 0)
                #expect(outcomes.snapshot().contains { $0.outcome == .donated })
            } else {
                #expect(stats.speculativeFilesWritten == 0)
                #expect(outcomes.snapshot().contains { $0.outcome == .skippedNovel })
            }
            #expect(stats.filesWritten == stats.speculativeFilesWritten)
            await bridge.shutdown()
        }
    }
}

private func makeBridge(
    engine: any CBv2Engine,
    tokenizer: StubTokenizer = StubTokenizer(),
    modelId: String = "gemma-4-27b-it",
    eosTokenIds: Set<Int> = [2],
    extraEOSTokens: [String] = [],
    stopStringScope: CBv2StopStringScope? = nil,
    defaultMaxTokens: Int = 4096,
    kvBytesPerToken: Int = 0,
    fixedRequestBytes: Int = 0,
    auxiliaryBytesPerToken: Int = 0,
    auxiliaryTokenGranularity: Int = 1,
    auxiliaryTokenAllocationPadding: Int = 0,
    kvBudget: GlobalKVCacheBudget? = nil,
    ssdPrefixCache: SSDPrefixCache? = nil,
    ssdHybridCheckpointStore: SSDHybridCheckpointStore? = nil,
    kvBackendKind: EngineV2KVBackendKind = .contiguous,
    terminalBeforeCheckpointPublication: Bool = false,
    telemetry: TelemetrySink? = nil
) -> EngineV2Bridge {
    EngineV2Bridge(
        engine: engine,
        modelId: modelId,
        tokenizer: TokenizerHandle(tokenizer),
        eosTokenIds: eosTokenIds,
        extraEOSTokens: extraEOSTokens,
        stopStringScope: stopStringScope,
        defaultMaxTokens: defaultMaxTokens,
        maxConcurrentRequests: 4,
        kvBytesPerToken: kvBytesPerToken,
        fixedRequestBytes: fixedRequestBytes,
        auxiliaryBytesPerToken: auxiliaryBytesPerToken,
        auxiliaryTokenGranularity: auxiliaryTokenGranularity,
        auxiliaryTokenAllocationPadding: auxiliaryTokenAllocationPadding,
        kvBudget: kvBudget,
        ssdPrefixCache: ssdPrefixCache,
        ssdHybridCheckpointStore: ssdHybridCheckpointStore,
        kvBackendKind: kvBackendKind,
        terminalBeforeCheckpointPublication: terminalBeforeCheckpointPublication,
        emitTelemetry: telemetry?.callback()
    )
}

private func makeRequest(
    temperature: Float? = nil,
    topP: Float? = nil,
    topK: Int? = nil,
    maxTokens: Int? = nil,
    repetitionPenalty: Float? = nil,
    presencePenalty: Float? = nil,
    frequencyPenalty: Float? = nil,
    stop: StopSequences? = nil,
    seed: UInt64? = nil,
    user: String? = nil,
    promptCacheKey: String? = nil,
    logitBias: [String: Float]? = nil,
    logprobs: Bool? = nil,
    topLogprobs: Int? = nil
) -> ChatCompletionRequest {
    ChatCompletionRequest(
        model: "gemma-4-27b-it",
        messages: [ChatMessage(role: "user", content: "hi")],
        temperature: temperature,
        top_p: topP,
        top_k: topK,
        max_tokens: maxTokens,
        repetition_penalty: repetitionPenalty,
        presence_penalty: presencePenalty,
        frequency_penalty: frequencyPenalty,
        stop: stop,
        seed: seed,
        user: user,
        prompt_cache_key: promptCacheKey,
        logit_bias: logitBias,
        logprobs: logprobs,
        top_logprobs: topLogprobs
    )
}

private func makeBridgeStagedCache(
    parent: URL,
    budget: GlobalKVCacheBudget
) async throws -> (cache: SSDPrefixCache, prompt: [Int]) {
    _ = LiveInferenceFixtures.ensureMetallibColocated()
    let root = parent.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
    try SSDBlockStore.prepareModelRoot(dedicatedRoot: parent, modelRoot: root)
    let layerKinds = [
        CBv2LayerKind(attention: .full, headDim: 4, kvHeads: 1, queryHeads: 1)
    ]
    let cache = SSDPrefixCache(
        config: .init(
            modelId: "bridge-stage-model",
            promptContractID: "bridge-stage-contract",
            weightHash: "bridge-stage-weight",
            blockSize: 8,
            adoptionBoundTokens: 0,
            nominalFullKVBytesPerToken: 16,
            layoutEpoch: SSDBlockStore.layoutEpoch(blockSize: 8, layerKinds: layerKinds),
            root: root,
            dedicatedRoot: parent,
            ttlSeconds: 900,
            minEffectiveTokens: 8,
            maxStageBytes: 1 << 20,
            maxStageMillis: 10_000,
            nowSeconds: { 10_000 }),
        kekKey: SymmetricKey(size: .bits256),
        kvBudget: budget,
        diskBudget: SSDDiskBudget(),
        maxWriteBytesPerDay: 0,
        diskBudgetBytes: { 1 << 20 })
    let tokenCount = 64
    let shape = [1, 1, tokenCount, 4]
    let keys = MLXArray(0 ..< shape.reduce(1, *)).reshaped(shape).asType(.float16)
    let values = keys + 1
    eval(keys, values)
    cache.donate(
        tokens: Array(0 ..< tokenCount),
        snapshots: [(keys: keys, values: values, offset: tokenCount)],
        layerKinds: layerKinds,
        cacheSalt: "scope")
    await cache.waitForWritesForTesting()
    guard cache.index.count == 8 else {
        cache.close()
        throw BridgeFixtureError.cacheDidNotPersist
    }
    return (cache, Array(0 ..< tokenCount) + [999])
}

private enum BridgeFixtureError: Error {
    case cacheDidNotPersist
}

// MARK: - Translation

@Suite("EngineV2 translation: ChatCompletionRequest → CBv2Request")
struct EngineV2TranslationTests {

    @Test("full request translates field-by-field")
    func fullFieldTranslation() {
        let request = makeRequest(
            temperature: 0.7, topP: 0.9, topK: 40, maxTokens: 128,
            repetitionPenalty: 1.1, presencePenalty: 0.5, frequencyPenalty: 0.25,
            stop: .multiple(["a", "b"]), seed: 42,
            logitBias: ["50256": -100], logprobs: true, topLogprobs: 5
        )
        let cbv2 = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(9),
            promptTokens: [1, 2, 3],
            request: request,
            defaultMaxTokens: 4096,
            stopTokenIds: [2, 7]
        )
        #expect(cbv2.id == CBv2RequestID(9))
        #expect(cbv2.promptTokens == [1, 2, 3])
        #expect(cbv2.maxTokens == 128)
        #expect(cbv2.stopTokens == [2, 7])
        #expect(cbv2.stopStrings == ["a", "b"])
        #expect(cbv2.priority == 0)
        #expect(cbv2.sampling.temperature == 0.7)
        #expect(cbv2.sampling.topP == 0.9)
        #expect(cbv2.sampling.topK == 40)
        #expect(cbv2.sampling.repetitionPenalty == 1.1)
        #expect(cbv2.sampling.presencePenalty == 0.5)
        #expect(cbv2.sampling.frequencyPenalty == 0.25)
        #expect(cbv2.sampling.seed == 42)
        #expect(cbv2.sampling.logitBias == [50256: -100])
        #expect(cbv2.sampling.topLogprobs == 5)
    }

    @Test("unset knobs collapse to legacy defaults (greedy temperature 0)")
    func defaultTranslation() {
        let cbv2 = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(1),
            promptTokens: [1],
            request: makeRequest(),
            defaultMaxTokens: 2048,
            stopTokenIds: []
        )
        // Legacy engine path uses `request.temperature ?? 0.0` — pinned here
        // so v2 can't drift to the contract's 1.0 default.
        #expect(cbv2.sampling.temperature == 0.0)
        #expect(cbv2.sampling.topP == 1.0)
        #expect(cbv2.sampling.topK == 0)
        #expect(cbv2.sampling.repetitionPenalty == 1.0)
        #expect(cbv2.sampling.frequencyPenalty == 0)
        #expect(cbv2.sampling.presencePenalty == 0)
        #expect(cbv2.sampling.seed == nil)
        #expect(cbv2.sampling.logitBias.isEmpty)
        #expect(cbv2.sampling.topLogprobs == 0)
        // maxTokens defaulting matches BatchScheduler.resolvedMaxTokens.
        #expect(cbv2.maxTokens == 2048)
        #expect(cbv2.stopStrings.isEmpty)
    }

    @Test("logit_bias string keys parse to token ids; junk keys are dropped")
    func logitBiasParsing() {
        let parsed = EngineV2Translation.parseLogitBias([
            "50256": -100,
            " 42 ": 1.5,      // whitespace-tolerant
            "abc": 5,         // non-numeric → dropped
            "-7": 3,          // negative id → dropped
        ])
        #expect(parsed == [50256: -100, 42: 1.5])
        #expect(EngineV2Translation.parseLogitBias(nil).isEmpty)
        #expect(EngineV2Translation.parseLogitBias([:]).isEmpty)
    }

    @Test("parseLogitBias reports a dropped-key count for the silent-drop signal (fix #9)")
    func logitBiasDroppedCount() {
        let result = EngineV2Translation.parseLogitBiasCountingDropped([
            "50256": -100,   // valid
            "abc": 5,        // non-numeric → dropped
            "-7": 3,         // negative → dropped
            " 9 ": 1,        // valid (whitespace tolerant)
        ])
        #expect(result.bias == [50256: -100, 9: 1])
        #expect(result.dropped == 2)
        // All-valid → zero dropped; nil/empty → zero dropped.
        #expect(EngineV2Translation.parseLogitBiasCountingDropped(["1": 2]).dropped == 0)
        #expect(EngineV2Translation.parseLogitBiasCountingDropped(nil).dropped == 0)
    }

    @Test("logprobs/top_logprobs mapping (0 = none; chosen-token → 1; clamp 20)")
    func topLogprobsMapping() {
        #expect(EngineV2Translation.topLogprobs(logprobs: nil, topLogprobs: nil) == 0)
        #expect(EngineV2Translation.topLogprobs(logprobs: false, topLogprobs: 3) == 0)
        // Contract can't express "chosen token only" — maps to 1 (see
        // CONTRACT-ISSUES-H-provider.md §2).
        #expect(EngineV2Translation.topLogprobs(logprobs: true, topLogprobs: nil) == 1)
        #expect(EngineV2Translation.topLogprobs(logprobs: true, topLogprobs: 0) == 1)
        #expect(EngineV2Translation.topLogprobs(logprobs: true, topLogprobs: 5) == 5)
        #expect(EngineV2Translation.topLogprobs(logprobs: true, topLogprobs: 50) == 20)
    }

    @Test("cacheScope maps onto CBv2Request.cacheSalt; \"\" maps to nil")
    func cacheSaltMapping() {
        // TB-007 forward plumbing: a non-empty tenant scope becomes the
        // per-request salt; unscoped ("") falls back to nil so the engine
        // uses its cache-level salt (byte-identical pre-salt hashes).
        let salted = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(1), promptTokens: [1], request: makeRequest(),
            defaultMaxTokens: 16, stopTokenIds: [], cacheScope: "tenant-a")
        #expect(salted.cacheSalt == "tenant-a")
        let unsalted = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(2), promptTokens: [1], request: makeRequest(),
            defaultMaxTokens: 16, stopTokenIds: [])
        #expect(unsalted.cacheSalt == nil)
    }

    @Test("engine logprobs convert to the OpenAI streaming entry shape")
    func sseTokenLogprobConversion() {
        let names = [10: "Hi", 11: "Yo"]
        var decodedTokens: [Int] = []
        let entries = EngineV2Translation.sseTokenLogprobs(
            [
                CBv2TokenLogprob(
                    token: 10, logprob: -0.25,
                    topLogprobs: [(token: 10, logprob: -0.25), (token: 11, logprob: -1.5)]
                ),
                CBv2TokenLogprob(token: 11, logprob: -0.5),
            ],
            decodeToken: {
                decodedTokens.append($0)
                return names[$0] ?? "?"
            }
        )
        #expect(entries.count == 2)
        #expect(entries[0].token == "Hi")
        #expect(entries[0].logprob == -0.25)
        #expect(entries[0].bytes == [72, 105])  // UTF-8 of "Hi"
        #expect(entries[0].topLogprobs.count == 2)
        #expect(entries[0].topLogprobs[1].token == "Yo")
        #expect(entries[0].topLogprobs[1].logprob == -1.5)
        #expect(entries[0].topLogprobs[1].bytes == [89, 111])
        // No alternatives requested → empty top_logprobs, entry still carried.
        #expect(entries[1].token == "Yo")
        #expect(entries[1].topLogprobs.isEmpty)
        #expect(decodedTokens == [10, 11, 11])
    }

    @Test("logprobs preserve Unicode bytes and alternative probabilities")
    func sseTokenLogprobUnicode() {
        let entries = EngineV2Translation.sseTokenLogprobs(
            [CBv2TokenLogprob(
                token: 10, logprob: -0.5,
                topLogprobs: [(token: 11, logprob: -0.1), (token: 10, logprob: -0.6)])],
            decodeToken: { $0 == 10 ? "é🙂" : "" })
        #expect(entries[0].bytes == [195, 169, 240, 159, 153, 130])
        #expect(entries[0].topLogprobs[0].token == "")
        #expect(entries[0].topLogprobs[0].bytes == [])
        #expect(entries[0].topLogprobs[1].token == entries[0].token)
        #expect(entries[0].topLogprobs[1].bytes == entries[0].bytes)
        #expect(entries[0].topLogprobs[1].logprob == -0.6)
    }

    @Test("stop resolution follows buildStopTokenIds semantics")
    func stopResolution() {
        // model EOS ∪ tokenizer EOS ∪ resolvable extra EOS tokens.
        let resolved = EngineV2Translation.stopTokenIds(
            eosTokenIds: [1, 2],
            tokenizerEOSTokenId: 2,
            extraEOSTokens: ["<|eot|>", "<|unknown|>"],
            convertTokenToId: { ["<|eot|>": 7][$0] }
        )
        #expect(resolved == [1, 2, 7])
    }

    @Test("bridge resolves the stop set once at construction and stamps every request")
    func bridgeStampsStopTokens() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
        ]))
        let bridge = makeBridge(
            engine: engine,
            tokenizer: StubTokenizer(),   // eos "</s>" → 2
            eosTokenIds: [1],
            extraEOSTokens: ["<|eot|>"]   // → 7
        )
        let stream = await bridge.submit(request: makeRequest())
        _ = await record(stream)
        #expect(engine.submitted.count == 1)
        #expect(engine.submitted[0].stopTokens == [1, 2, 7])
        // Tokenization went through the tokenizer's chat-template path.
        #expect(engine.submitted[0].promptTokens == [1, 2, 3, 4, 5])
    }

    @Test("bridge stamps the tenant cache scope as CBv2Request.cacheSalt")
    func bridgeStampsCacheSalt() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
        ]))
        let bridge = makeBridge(engine: engine)
        // Coordinator path shape: scope decoded out-of-band, passed explicitly.
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2], request: makeRequest(), requestId: "req-salt-1",
            cacheScope: "tenant-scope"))
        // Caller-controlled body fields never become cache identity.
        _ = await record(await bridge.submit(
            request: makeRequest(promptCacheKey: "consumer-key"),
            requestId: "req-salt-2"))
        _ = await record(await bridge.submit(
            request: makeRequest(user: "user-77"), requestId: "req-salt-3"))
        // No tenant identity at all → nil (engine cache-level salt fallback).
        _ = await record(await bridge.submit(
            request: makeRequest(), requestId: "req-salt-4"))
        #expect(engine.submitted.count == 4)
        #expect(engine.submitted[0].cacheSalt == "tenant-scope")
        #expect(engine.submitted[1].cacheSalt == nil)
        #expect(engine.submitted[2].cacheSalt == nil)
        #expect(engine.submitted[3].cacheSalt == nil)
    }

    @Test("the early terminal reaches the engine for seeded requests too, with a random stream of their own")
    func earlyTerminalIncludesSeededRequests() async {
        for enabled in [false, true] {
            let engine = ScriptedCBv2Engine(script: .stream([
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 2, completionTokens: 0))
            ]))
            let bridge = makeBridge(engine: engine, terminalBeforeCheckpointPublication: enabled)
            _ = await record(await bridge.submitTokenized(
                promptTokens: [1, 2], request: makeRequest(), requestId: "unseeded",
                cacheScope: "tenant"))
            // Its engine ID can outlive the answer, so a seeded request names its random stream instead.
            _ = await record(await bridge.submitTokenized(
                promptTokens: [1, 2], request: makeRequest(seed: 7), requestId: "seeded",
                cacheScope: "tenant"))
            #expect(engine.submitted.map(\.terminalPrecedesCheckpointPublication) == [enabled, enabled])
            #expect(engine.submitted.map { $0.sampling.randomStream != nil } == [false, enabled])
        }
    }

    @Test("a first-sight donor takes the early terminal without the opt-in; a seeded one keeps the ordinary order")
    func firstSightDonorTerminalOrder() async throws {
        let demand = SSDCheckpointDonationDemand(repeatedPrefixTokens: 0, firstSightTokens: 2048)
        var early: [Bool] = []
        for seed in [nil, 7] as [UInt64?] {
            let engine = ScriptedCBv2Engine(script: .stream([
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 2, completionTokens: 0))
            ]))
            let bridge = makeBridge(engine: engine)
            _ = await record(await bridge.submitTokenized(
                promptTokens: [1, 2], request: makeRequest(seed: seed), requestId: "first-sight",
                cacheScope: "session", donationDemand: demand))
            early.append(try #require(engine.submitted.first).terminalPrecedesCheckpointPublication)
            await bridge.shutdown()
        }
        #expect(early == [true, false])
    }
}

@Suite("EngineV2 matched stop sequence")
struct EngineV2MatchedStopSequenceTests {
    @Test("returns the exact first caller sequence present in generated text")
    func exactMatchedSequence() {
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["<later>", "<stop>", "<other>"],
            generatedText: "answer<stop>ignored<later>"
        ) == "<stop>")
    }

    @Test("preserves caller order for same-position overlapping sequences")
    func overlappingSequenceOrder() {
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["<stop>", "<stop>long"],
            generatedText: "answer<stop>long"
        ) == "<stop>")
    }

    @Test("natural EOS does not invent a matched sequence")
    func noMatchedSequence() {
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["<stop>", "<other>"],
            generatedText: "natural ending"
        ) == nil)
    }

    @Test("a scoped model reports only the stop that ended its answer")
    func scopedMatchedSequence() {
        let scope = ModelEOSPolicy.stopStringScope(modelId: "gpt-oss-20b")
        let analysis = "<|channel|>analysis<|message|>The answer: Canberra. Done.<|end|>"
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["."],
            generatedText: analysis + "<|start|>assistant<|channel|>final<|message|>It is Canberra",
            scope: scope
        ) == nil, "a period in the analysis did not stop the request")
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["!", "."],
            generatedText: analysis + "<|start|>assistant<|channel|>final<|message|>It is Canberra. More",
            scope: scope
        ) == ".")
    }

    @Test("GPT-OSS requests carry the bridge's stop-string scope")
    func translationCarriesStopScope() {
        let scope = ModelEOSPolicy.stopStringScope(modelId: "gpt-oss-20b")
        let request = ChatCompletionRequest(
            model: "gpt-oss-20b", messages: [ChatMessage(role: "user", content: "hi")],
            stop: .multiple(["\n\n"]))
        let scoped = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(1), promptTokens: [1], request: request, defaultMaxTokens: 16,
            stopTokenIds: [], stopStringScope: scope)
        #expect(scoped.stopStrings == ["\n\n"])
        #expect(scoped.stopStringScope == scope)
        let unscoped = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(2), promptTokens: [1], request: request, defaultMaxTokens: 16,
            stopTokenIds: [])
        #expect(unscoped.stopStringScope == nil)
    }

    @Test("a scoped report names the stop that matched, not one that only starts there")
    func scopedReportNamesTheMatchingCandidate() {
        let inside = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: "<think>", parsesToolCalls: true)
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["\n", "\nUser:"], generatedText: "r</think>\n\nUser: hi", scope: inside
        ) == "\nUser:", "a bare newline before the answer does not stop it")
        let outside = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: nil, parsesToolCalls: true)
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["A<th", "A"], generatedText: "xA<think>r</think>", scope: outside
        ) == "A", "a stop never matches into a span")
    }

    @Test("a request's stop scope reaches the engine and the reported sequence")
    func requestScopeReachesEngineAndReport() async {
        // Gemma 4 with reasoning on: a period in the thought, "!" in the answer.
        let tokenizer = StubTokenizer(decodeTable: [
            20: "<|channel>", 21: "thought\nIt is A.", 22: "<channel|>", 23: "A!",
        ])
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "", tokens: [20, 21, 22, 23], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 4)),
        ]))
        let bridge = makeBridge(engine: engine, tokenizer: tokenizer)
        let scope = ReasoningStopScope.scope(reasoningParser: .gemma4, reasoningPrefix: nil, parsesToolCalls: true)
        let signal = EngineV2RequestUsageSignal()
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(stop: .multiple([".", "!"])),
            usageSignal: signal,
            stopStringScope: scope
        ))
        #expect(engine.submitted.first?.stopStringScope == scope)
        #expect(signal.matchedStopSequence == "!", "the thought's period did not stop it")
    }

    @Test("a request's scope replaces the model's, which applies otherwise")
    func modelScopeIsTheDefault() async {
        let harmony = ModelEOSPolicy.stopStringScope(modelId: "gpt-oss-20b")
        let think = ReasoningStopScope.scope(reasoningParser: .qwen3, reasoningPrefix: "<think>", parsesToolCalls: true)
        for (modelScope, requestScope, expected) in [
            (harmony, nil, harmony), (nil, nil, nil), (harmony, think, think),
        ] {
            let engine = ScriptedCBv2Engine(script: .stream([
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0)),
            ]))
            let bridge = makeBridge(engine: engine, stopStringScope: modelScope)
            _ = await record(await bridge.submitTokenized(
                promptTokens: [1, 2, 3], request: makeRequest(stop: .single(".")),
                stopStringScope: requestScope))
            #expect(engine.submitted.first?.stopStringScope == expected)
        }
    }

    @Test("compares Unicode scalars exactly rather than canonically")
    func unicodeScalarExactness() {
        #expect(EngineV2Bridge.matchedStopSequence(
            candidates: ["cafe\u{301}"],
            generatedText: "caf\u{E9}"
        ) == nil)
    }

    @Test("natural EOS token rendering cannot impersonate a stop string")
    func eosRenderingIsExcluded() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "", tokens: [2], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine, eosTokenIds: [2])
        let signal = EngineV2RequestUsageSignal()
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(stop: .single("t2")),
            usageSignal: signal
        ))
        #expect(signal.matchedStopSequence == nil)
    }

    @Test("engine stop records the exact matched caller sequence")
    func engineStopRecordsMatch() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "", tokens: [9], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let signal = EngineV2RequestUsageSignal()
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(stop: .single("t9")),
            usageSignal: signal
        ))
        #expect(signal.matchedStopSequence == "t9")
    }

    @Test("finish-time detokenizer flush records a matched caller sequence")
    func lengthFinishRecordsFlushMatch() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "", tokens: [9], logprobs: nil),
            .finished(reason: .length, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let signal = EngineV2RequestUsageSignal()
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(stop: .single("t9")),
            usageSignal: signal
        ))
        #expect(signal.matchedStopSequence == "t9")
    }
}

// MARK: - Event framing (fixture-compare against the legacy stream shape)

@Suite("EngineV2 event framing matches the legacy GenerationEvent shape")
struct EngineV2EventFramingTests {

    @Test("happy path: chunks then a single usage info, then finish")
    func happyPath() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "Hello", tokens: [10], logprobs: nil),
            .delta(text: " world", tokens: [11], logprobs: nil),
            // Empty-text delta (BPE intermediate): counted, never yielded.
            .delta(text: "", tokens: [12], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 3)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, tps) = await record(
            await bridge.submit(request: makeRequest())
        )
        // Recorded legacy shape (BatchScheduler+EngineBridge): every
        // non-empty text delta is one `.chunk`, a successful terminal is
        // exactly one `.info(prompt, completion, tps)`, then finish.
        let legacyShape: [RecordedEvent] = [
            .chunk("Hello"),
            .chunk(" world"),
            .info(prompt: 5, completion: 3),
        ]
        #expect(events == legacyShape)
        #expect(tps.count == 1)
        #expect(tps[0] >= 0)
    }

    @Test("length finish frames usage like stop but preserves finish_reason 'length'")
    func lengthFramesLikeStop() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "x", tokens: [10], logprobs: nil),
            // Terminal under-reports the prompt (4 < the 5 tokens the bridge
            // tokenized) — the bridge-known count wins (legacy max() rule).
            .finished(reason: .length, usage: CBv2Usage(promptTokens: 4, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [.chunk("x"), .info(prompt: 5, completion: 1)])
    }

    /// Deadline-first-principles regression: a typed platform/engine terminal
    /// used to be flattened into a generic string error with ZERO usage. It now
    /// surfaces as `.terminal` carrying the machine-readable cause AND the
    /// engine-reconciled usage the watchdog observed before firing.
    @Test("typed platform terminal surfaces as .terminal with cause + reconciled usage")
    func typedTerminalCarriesCauseAndUsage() async {
        // Watchdog-style: no deltas, the engine reports the real counts it saw.
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .terminal(cause: .decodeStall, message: "decode made no progress"),
                usage: CBv2Usage(promptTokens: 11, completionTokens: 5)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [.terminal(cause: .decodeStall, prompt: 11, completion: 5)])
        // It is NOT flattened into a legacy string error.
        #expect(!events.contains { if case .error = $0 { return true }; return false })
    }

    /// `.legacyRequestTimeout` (the rollback kill-switch's terminal) has NO wire
    /// cause — the bridge must fall back to the legacy `.error(String)` shape
    /// byte-for-byte, never guess a typed cause.
    @Test(".legacyRequestTimeout has no wire cause → legacy .error string")
    func legacyTimeoutTerminalStaysLegacyError() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .terminal(
                    cause: .legacyRequestTimeout, message: "request exceeded 120s deadline"),
                usage: CBv2Usage(promptTokens: 3, completionTokens: 0)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [.error("request exceeded 120s deadline")])
    }

    /// Regression: the v2 bridge used to flatten `.length` into the same
    /// `.info` shape as `.stop`, so clients saw finish_reason "stop" on a
    /// max_tokens truncation. The reason now rides on GenerationEvent.info.
    @Test("finish reason threads through: .length => 'length', .stop => 'stop', cancel partial => nil")
    func finishReasonThreadsThroughInfoEvent() async {
        func terminalReason(_ finish: CBv2FinishReason) async -> String?? {
            let engine = ScriptedCBv2Engine(script: .stream([
                .delta(text: "x", tokens: [10], logprobs: nil),
                .finished(reason: finish, usage: CBv2Usage(promptTokens: 4, completionTokens: 1)),
            ]))
            let bridge = makeBridge(engine: engine)
            var got: String?? = nil
            for await event in await bridge.submit(request: makeRequest()) {
                if case .info(_, _, _, let reason) = event {
                    got = .some(reason)
                }
            }
            return got
        }
        #expect(await terminalReason(.length) == .some("length"))
        #expect(await terminalReason(.stop) == .some("stop"))
        // Cancelled-with-work emits its usage info with a nil reason (the
        // terminal signal is the trailing "request cancelled" error).
        #expect(await terminalReason(.cancelled) == .some(String?.none))
    }

    @Test("terminal usage can only raise observed counts (billing-zero defense)")
    func usageMaxDefense() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "a", tokens: [10], logprobs: nil),
            .delta(text: "b", tokens: [11, 12], logprobs: nil),
            // Terminal under-reports (0 completion) — must not zero billing.
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [.chunk("a"), .chunk("b"), .info(prompt: 5, completion: 3)])
    }

    @Test("cancel that did work: usage info BEFORE the cancel error (legacy abort framing)")
    func cancelledWithWork() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "Hi", tokens: [10], logprobs: nil),
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [
            .chunk("Hi"),
            .info(prompt: 5, completion: 1),
            .error("request cancelled"),
        ])
    }

    @Test("cancel before any decode: prompt-only usage info, then cancel error")
    func cancelledWithoutWork() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 0, completionTokens: 0)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        // The bridge tokenized a 5-token prompt, so even a did-nothing
        // cancel reports prompt usage before the error — exactly the legacy
        // abort framing (`recordFinish` max()es the bridge-known prompt).
        #expect(events == [
            .info(prompt: 5, completion: 0),
            .error("request cancelled"),
        ])
    }

    @Test("engine error: error only — no info (legacy failure framing)")
    func engineError() async {
        let telemetry = TelemetrySink()
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "x", tokens: [10], logprobs: nil),
            .finished(
                reason: .error("metal command buffer failed"),
                usage: CBv2Usage(promptTokens: 4, completionTokens: 1)
            ),
        ]))
        let bridge = makeBridge(engine: engine, telemetry: telemetry)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [.chunk("x"), .error("metal command buffer failed")])
        // engine_v2-tagged inference_error telemetry (fixed operational
        // keys only — never the raw engine message).
        let errorEvents = telemetry.events.filter { $0.kind == .inferenceError }
        #expect(errorEvents.count == 1)
        #expect(errorEvents.first?.fields?["backend"]?.description == "engine_v2")
        #expect(errorEvents.first?.fields?["operation"]?.description == "engine_v2_error")
    }

    @Test("stream closed without terminal → teardown sentinel error")
    func teardownSentinel() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "partial", tokens: [10], logprobs: nil)
            // no .finished — engine torn down mid-request
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events == [
            .chunk("partial"),
            .error("request stream closed by engine teardown"),
        ])
        // Local bookkeeping must be dropped.
        let counters = await bridge._testCounters()
        #expect(counters.active == 0)
    }

    @Test("tokenize failure surfaces as a tokenize error without touching the engine")
    func tokenizeFailure() async {
        let engine = ScriptedCBv2Engine(script: .stream([]))
        var tokenizer = StubTokenizer()
        tokenizer.failTemplate = true
        let bridge = makeBridge(engine: engine, tokenizer: tokenizer)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events.count == 1)
        guard case .error(let message)? = events.first else {
            Issue.record("expected a tokenization error, got \(events)")
            return
        }
        #expect(message.hasPrefix("Failed to tokenize:"))
        #expect(engine.submitted.isEmpty)
    }
}

// MARK: - Logprobs passthrough (ordered delta metadata)

@Suite("EngineV2 logprobs passthrough")
struct EngineV2LogprobsPassthroughTests {

    @Test("delta metadata precedes exactly its text event in OpenAI entry shape")
    func logprobsFlowInEventOrder() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(
                text: "He", tokens: [10],
                logprobs: [
                    CBv2TokenLogprob(
                        token: 10, logprob: -0.1,
                        topLogprobs: [(token: 10, logprob: -0.1), (token: 12, logprob: -2.0)]
                    )
                ]),
            .delta(
                text: "llo", tokens: [11],
                logprobs: [CBv2TokenLogprob(token: 11, logprob: -0.9)]),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 2)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(
            request: makeRequest(logprobs: true, topLogprobs: 2),
            requestId: "req-lp"
        ))
        #expect(events.count == 5)
        guard case .logprobs(let first) = events[0], case .logprobs(let second) = events[2] else {
            Issue.record("expected event-bound metadata before each chunk")
            return
        }
        #expect(events[1] == .chunk("He") && events[3] == .chunk("llo"))
        #expect(events[4] == .info(prompt: 5, completion: 2))
        // Sampling translation asked the engine to capture logprobs.
        #expect(engine.submitted[0].sampling.topLogprobs == 2)
        // Entries arrive converted (StubTokenizer decodes id → "t<id>"),
        // in emission order, with alternatives preserved.
        let entries = first + second
        #expect(entries.count == 2)
        #expect(entries[0].token == "t10")
        #expect(entries[0].logprob == -0.1)
        #expect(entries[0].bytes == Array("t10".utf8).map(Int.init))
        #expect(entries[0].topLogprobs.count == 2)
        #expect(entries[0].topLogprobs[1].token == "t12")
        #expect(entries[1].token == "t11")
        #expect(entries[1].topLogprobs.isEmpty)
    }

    @Test("pair warmup counts content chunks, never metadata-only output")
    func pairWarmupIgnoresMetadataOnlyEvents() async {
        for text in ["", "visible"] {
            let engine = ScriptedCBv2Engine(script: .stream([
                .delta(text: text, tokens: [10],
                       logprobs: [CBv2TokenLogprob(token: 10, logprob: -0.5)])
                // No terminal: the actual bridge publishes its teardown error.
            ]))
            let bridge = makeBridge(engine: engine)
            let result = await ProviderLoop.runClusterPairWarmup(
                bridge: bridge, modelID: "gemma-4-27b-it", timeoutSeconds: 2)
            #expect(!result.succeeded)
            #expect(result.tokens == (text.isEmpty ? 0 : 1))
            #expect(result.detail == "request stream closed by engine teardown")
            await bridge.shutdown()
        }
    }

    @Test("nil/empty delta logprobs produce no metadata events")
    func noLogprobsNoEntries() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "x", tokens: [10], logprobs: nil),
            .delta(text: "y", tokens: [11], logprobs: []),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 2)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest(), requestId: "req-nolp"))
        #expect(events == [.chunk("x"), .chunk("y"), .info(prompt: 5, completion: 2)])
    }

    @Test("captured metadata needs no separately wired side channel")
    func logprobsNeedNoSideChannel() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(
                text: "x", tokens: [10],
                logprobs: [CBv2TokenLogprob(token: 10, logprob: -0.5)]),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events.count == 3)
        guard case .logprobs(let entries) = events.first else { Issue.record("missing metadata"); return }
        #expect(entries.map(\.token) == ["t10"])
        #expect(events[1] == .chunk("x") && events[2] == .info(prompt: 5, completion: 1))
    }
}

// MARK: - Error mapping (capacity → retryable class)

@Suite("EngineV2 admission-error mapping")
struct EngineV2ErrorMappingTests {

    @Test("capacityExhausted → canonical token_budget_exhausted string → retryable class")
    func capacityExhaustedIsRetryable() async {
        let engine = ScriptedCBv2Engine(
            script: .throwOnSubmit(
                CBv2KVError.capacityExhausted(needed: 5120, available: 1024)
            ))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events.count == 1)
        guard case .error(let message)? = events.first else {
            Issue.record("expected a single .error event, got \(events)")
            return
        }
        #expect(message == "token_budget_exhausted: request requires 5120 tokens but only 1024 available")
        // The exact classification the legacy engine's rejections get:
        // retryable capacity (→ 503 with backoff upstream).
        let classified = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
        #expect(classified == .tokenBudgetExhausted(message))
        #expect(ProviderLoop.mapInferenceErrorToStatus(classified) == 503)
    }

    @Test("engine queue-full sentinel maps to the legacy queue-full class (429), not token-budget (503)")
    func queueFullSentinelMapsToQueueFull() async {
        // `EngineV2.submit` throws `capacityExhausted(needed: 1, available: 0)`
        // when its waiting queue is full (`gauges.beginSubmit(maxWaiting:)`) or
        // it is draining for shutdown — a SLOT rejection, not a byte figure.
        // The legacy path classifies queue saturation as `.queueFull` (429 +
        // Retry-After), so the v2 mapping must preserve that distinction
        // (round-3 PR#499 P2).
        let engine = ScriptedCBv2Engine(
            script: .throwOnSubmit(
                CBv2KVError.capacityExhausted(needed: 1, available: 0)
            ))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        #expect(events.count == 1)
        guard case .error(let message)? = events.first else {
            Issue.record("expected a single .error event, got \(events)")
            return
        }
        // The exact canonical string the legacy planner emits for a full
        // queue (`BatchSchedulerTypes.RejectionReason.queueFull`) — no new
        // classification strings on the wire.
        #expect(message == "token_budget_exhausted: request queue full")
        let classified = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
        #expect(classified == .queueFull(message))
        #expect(ProviderLoop.mapInferenceErrorToStatus(classified) == 429)
    }

    @Test("real byte figures near the sentinel still classify as token-budget capacity")
    func nearSentinelByteFiguresStayTokenBudget() {
        // Only the exact slot-rejection sentinel (needed == 1, available ≤ 0)
        // is queue-full; a genuine byte-ledger rejection always carries
        // needed = a multiple of the per-token KV cost (≫ 1).
        let byteReject = EngineV2Translation.admissionErrorMessage(
            for: CBv2KVError.capacityExhausted(needed: 2, available: 0))
        #expect(!byteReject.contains("queue full"))
        #expect(MultiModelBatchSchedulerEngineError.fromSchedulerMessage(byteReject)
            == .tokenBudgetExhausted(byteReject))
        // needed == 1 with real headroom is not the sentinel either.
        let withHeadroom = EngineV2Translation.admissionErrorMessage(
            for: CBv2KVError.capacityExhausted(needed: 1, available: 512))
        #expect(!withHeadroom.contains("queue full"))
    }

    @Test("backendIneligible → non-retryable generation failure")
    func backendIneligibleIsNotRetryable() async {
        let engine = ScriptedCBv2Engine(
            script: .throwOnSubmit(
                CBv2KVError.backendIneligible(reason: "sinks unsupported")
            ))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(request: makeRequest()))
        guard case .error(let message)? = events.first else {
            Issue.record("expected a single .error event, got \(events)")
            return
        }
        let classified = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
        #expect(classified == .generationFailed(message))
    }

    @Test("unknown submit error → generic failure, never claims capacity")
    func unknownErrorIsGeneric() {
        struct Boom: Error {}
        let message = EngineV2Translation.admissionErrorMessage(for: Boom())
        #expect(!message.contains("token_budget_exhausted"))
        let classified = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
        #expect(classified == .generationFailed(message))
    }

    @Test("duplicate request id is rejected with the legacy planner message")
    func duplicateRequestId() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        _ = await bridge.submit(request: makeRequest(), requestId: "req-dup")
        let (events, _) = await record(
            await bridge.submit(request: makeRequest(), requestId: "req-dup")
        )
        #expect(events == [.error("token_budget_exhausted: duplicate request ID")])
        // Only the first submit reached the engine.
        #expect(engine.submitted.count == 1)
        // Deterministic client fault (400), not a retryable capacity error.
        if case .error(let message)? = events.first {
            let classified = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
            #expect(classified == .requestRejected(message))
        }
    }
}

// MARK: - Cancellation

@Suite("EngineV2 cancellation wiring")
struct EngineV2CancellationTests {

    @Test("bridge cancel maps the provider request-id to the minted engine id")
    func bridgeCancelMapsId() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let budget = TestBudgets.ample()
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: 4_000,
            kvBudget: budget)
        let stream = await bridge.submit(request: makeRequest(), requestId: "req-abc")
        let engineId = await bridge._testEngineRequestId(for: "req-abc")
        #expect(engineId != nil)
        #expect(await budget.outstandingReservedBytes() > 0)

        await bridge.cancel(requestId: "req-abc")
        #expect(engine.cancelled == [engineId!])

        // Engine delivers the cancelled terminal; the stream tears down
        // with the legacy abort framing.
        engine.manualContinuation?.yield(
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 5, completionTokens: 0)))
        engine.manualContinuation?.finish()
        let (events, _) = await record(stream)
        #expect(events.last == .error("request cancelled"))
        #expect(await bridge._testEngineRequestId(for: "req-abc") == nil)
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("cancel for an unknown id is a no-op")
    func cancelUnknownId() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        await bridge.cancel(requestId: "req-never-submitted")
        #expect(engine.cancelled.isEmpty)
    }

    @Test("runtime fan-out (the ProviderLoop handleCancellation hook path)")
    func runtimeFanOut() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let runtime = EngineV2Runtime()
        await runtime.register(modelId: "gemma-4-27b-it", bridge: bridge)

        // Hold the stream for the whole test: dropping it would fire
        // `onTermination(.cancelled)` and race a second (idempotent)
        // engine cancel into the count assertions below.
        let stream = await bridge.submit(request: makeRequest(), requestId: "req-xyz")
        let owned = await runtime.cancel(requestId: "req-xyz")
        #expect(owned)
        #expect(engine.cancelled.count == 1)

        // Unknown id: no bridge owns it (legacy path's request).
        let unowned = await runtime.cancel(requestId: "req-legacy")
        #expect(!unowned)
        #expect(engine.cancelled.count == 1)
        withExtendedLifetime(stream) {}
    }
}

// MARK: - Capacity mapping

@Suite("EngineV2 capacity: CBv2CapacitySnapshot → BackendSlotCapacity")
struct EngineV2CapacityTests {

    @Test("budget fields follow the legacy committed/worst-case contract; activeTokens stays engine truth")
    func snapshotMapping() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 2,
                waitingRequests: 3,
                kvBytesInUse: 4_000_000,
                kvBytesCapacity: 40_000_000,
                activeTokens: 1000,
                stepsExecuted: 12345
            ))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000)
        // Two accepted long-max_tokens requests whose KV has barely
        // materialized: committed worst case = (5+100) + (3+200) = 308.
        _ = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(maxTokens: 100),
            requestId: "req-cap-a")
        _ = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 200),
            requestId: "req-cap-b")
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.model == "gemma-4-27b-it")
        #expect(slot.state == "running")
        #expect(slot.numRunning == 2)
        #expect(slot.numWaiting == 3)
        // Engine truth: the real KV-resident token count, NOT the worst case.
        #expect(slot.activeTokens == 1000)
        // Coordinator admission-gate fields: the COMMITTED worst-case
        // reservation (legacy `activeTokenBudgetUsed` semantics) — a request
        // that has only materialized a prefix still holds its full budget.
        #expect(slot.maxTokensPotential == 308)
        #expect(slot.activeTokenBudgetUsed == 308)
        #expect(slot.queuedTokenBudget == 0)
        // Budget ceiling: the engine's byte capacity in tokens.
        #expect(slot.activeTokenBudgetMax == 10000)   // 40 MB / 4000 B-per-token
        #expect(slot.kvBytesPerToken == 4000)
        #expect(slot.maxConcurrency == 4)
        // The engine's own monotonic step counter flows straight through.
        #expect(slot.stepsExecuted == 12345)
        #expect(!slot.wedgeSuspected)
    }

    @Test("idle when nothing runs; budget gate disengaged when kvBytesPerToken unknown")
    func idleAndFallback() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0,
                waitingRequests: 0,
                kvBytesInUse: 123,
                kvBytesCapacity: 456,
                activeTokens: 17
            ))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 0)
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.state == "idle")
        // Engine truth flows through; no committed requests ⇒ zero budget
        // used, and an unknown rate reports budgetMax 0 so the coordinator's
        // budget gate disengages instead of trusting an invented budget.
        #expect(slot.activeTokens == 17)
        #expect(slot.activeTokenBudgetUsed == 0)
        #expect(slot.activeTokenBudgetMax == 0)
    }

    @Test("fixed and block-rounded request bytes are reflected in heartbeat tokens")
    func fixedAndAuxiliaryHeartbeatAccounting() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 1, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 40_000, activeTokens: 1))
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: 100,
            fixedRequestBytes: 250,
            auxiliaryBytesPerToken: 20,
            auxiliaryTokenGranularity: 4,
            auxiliaryTokenAllocationPadding: 1)
        _ = await bridge.submitTokenized(
            promptTokens: [1], request: makeRequest(maxTokens: 4),
            requestId: "req-fixed-aux")

        #expect(await bridge.requestReservationBytes(tokenCount: 5) == 810)
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.maxTokensPotential == 5)
        #expect(slot.activeTokenBudgetUsed == 9)
        #expect(slot.activeTokenBudgetMax == 390)
    }

    @Test("finished requests release their committed budget from the heartbeat")
    func budgetReleasedOnFinish() async {
        let engine = ScriptedCBv2Engine(
            script: .stream([
                .delta(text: "x", tokens: [10], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
            ]),
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 40_000_000, activeTokens: 0
            ))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(maxTokens: 100),
            requestId: "req-cap-done"))
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.activeTokenBudgetUsed == 0)
        #expect(slot.maxTokensPotential == 0)
    }

    @Test("wedge counters flow into the slot (admits / first tokens / engine steps)")
    func wedgeCountersInSlot() async {
        let engine = ScriptedCBv2Engine(
            script: .stream([
                .delta(text: "hello", tokens: [10], logprobs: nil),
                .finished(
                    reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
            ]),
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 0, activeTokens: 0, stepsExecuted: 42
            ))
        let bridge = makeBridge(engine: engine)
        _ = await record(await bridge.submit(request: makeRequest()))
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.admits == 1)
        #expect(slot.firstTokensEmitted == 1)
        // Loop progress is the ENGINE's monotonic step counter (published in
        // the capacity snapshot every step), not an event-count proxy.
        #expect(slot.stepsExecuted == 42)
    }

    @Test("wedge trips only when the engine step counter flatlines under hanging admits")
    func wedgeRequiresStepFlatline() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 3, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 0, activeTokens: 0, stepsExecuted: 100
            ))
        let bridge = makeBridge(engine: engine)
        let t0 = ContinuousClock.Instant.now
        // Three admits that never produce a first token.
        for i in 0..<3 {
            _ = await bridge.submit(request: makeRequest(), requestId: "req-hang-\(i)")
        }
        // Baseline heartbeat: step counter first observed at 100.
        _ = await bridge.backendSlotCapacity(now: t0)
        // 11s later, counter still 100 → frozen loop + 3 hanging admits over
        // the stall threshold ⇒ wedge suspected; slot derates to "crashed".
        let wedged = await bridge.backendSlotCapacity(now: t0.advanced(by: .seconds(11)))
        #expect(wedged.wedgeSuspected)
        #expect(wedged.state == "crashed")
        // The counter advancing is proof of loop progress: same hanging
        // admits, but a moving engine is a slow prefill — NOT a wedge.
        engine.capacitySnapshot = CBv2CapacitySnapshot(
            activeRequests: 3, waitingRequests: 0, kvBytesInUse: 0,
            kvBytesCapacity: 0, activeTokens: 0, stepsExecuted: 101
        )
        let recovered = await bridge.backendSlotCapacity(now: t0.advanced(by: .seconds(22)))
        #expect(!recovered.wedgeSuspected)
        #expect(recovered.stepsExecuted == 101)
    }

    @Test("runtime capacity summary aggregates registered bridges")
    func runtimeCapacitySummary() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 1, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 0, activeTokens: 10
            ))
        let bridge = makeBridge(engine: engine)
        let runtime = EngineV2Runtime()

        // Empty registry (v2 off) → empty summary, legacy heartbeat unchanged.
        let empty = await runtime.capacitySummary()
        #expect(empty.slots.isEmpty)
        #expect(empty.activeRequests == 0)

        await runtime.register(modelId: "gemma-4-27b-it", bridge: bridge)
        _ = await bridge.submit(request: makeRequest(), requestId: "req-1")
        let summary = await runtime.capacitySummary()
        #expect(summary.slots.count == 1)
        #expect(summary.slots.first?.model == "gemma-4-27b-it")
        #expect(summary.activeRequests == 1)

        await runtime.unregister(modelId: "gemma-4-27b-it")
        let after = await runtime.capacitySummary()
        #expect(after.slots.isEmpty)
    }

    @Test("budget max clamps to the live fleet budget; nil clamp preserves the raw grant")
    func budgetMaxClampsToLiveFleetBudget() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 40_000_000, activeTokens: 0
            ))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000)
        // No clamp (unit callers / no fleet context): construction grant.
        let raw = await bridge.backendSlotCapacity()
        #expect(raw.activeTokenBudgetMax == 10000)
        // Fleet shrank the live budget below the grant: report the clamp.
        let clamped = await bridge.backendSlotCapacity(kvBytesBudgetClamp: 20_000_000)
        #expect(clamped.activeTokenBudgetMax == 5000)
        // A clamp ABOVE the grant never inflates the report.
        let above = await bridge.backendSlotCapacity(kvBytesBudgetClamp: 80_000_000)
        #expect(above.activeTokenBudgetMax == 10000)
        // Degenerate negative clamp reports 0, never traps.
        let negative = await bridge.backendSlotCapacity(kvBytesBudgetClamp: -1)
        #expect(negative.activeTokenBudgetMax == 0)
    }

    @Test("runtime summary recomputes each bridge's budget from live fleet residency")
    func runtimeSummaryAppliesFleetClamp() async {
        let gib: UInt64 = 1024 * 1024 * 1024
        let physical = 64 * gib
        let weights = Int(8 * gib)
        let rate = 4096
        let grant = EngineV2KVSizing.engineKVBytesCapacity(
            newModelWeightBytes: weights, coResidentWeightBytes: 0,
            existingEngineKVCapacities: [], physicalBytes: physical)
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: grant, activeTokens: 0
            ))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: rate)
        let runtime = EngineV2Runtime()
        await runtime.register(modelId: "gemma-4-27b-it", bridge: bridge)

        // Fleet unchanged since construction: reported max == the grant.
        let alone = await runtime.capacitySummary(
            fleetKV: EngineV2Runtime.FleetKVContext(
                totalResidentWeightBytes: UInt64(weights), physicalBytes: physical))
        #expect(alone.slots.first?.activeTokenBudgetMax == Int64(grant / rate))

        // A 12 GiB model loaded later (legacy — subtracts nothing from the
        // grant): the reported max shrinks by exactly its weights in tokens.
        let laterWeights = 12 * gib
        let grown = await runtime.capacitySummary(
            fleetKV: EngineV2Runtime.FleetKVContext(
                totalResidentWeightBytes: UInt64(weights) + laterWeights,
                physicalBytes: physical))
        #expect(grown.slots.first?.activeTokenBudgetMax
            == Int64((grant - Int(laterWeights)) / rate))

        // No fleet context (legacy callers): raw construction figures.
        let uncontexted = await runtime.capacitySummary()
        #expect(uncontexted.slots.first?.activeTokenBudgetMax == Int64(grant / rate))
    }
}

// MARK: - Config gating

@Suite("EngineV2 fail-loud factory (v0.7.5 one engine — no selection, no fallback)")
struct EngineV2FailLoudFactoryTests {

    @Test("retired selection env vars are detected for the startup WARN, never consulted")
    func retiredEnvDetection() {
        #expect(EngineV2Config.retiredEnvironmentKeysSet(environment: [:]).isEmpty)
        #expect(
            EngineV2Config.retiredEnvironmentKeysSet(
                environment: ["DARKBLOOM_ENGINE_V2": "0"])
                == ["DARKBLOOM_ENGINE_V2"])
        #expect(
            EngineV2Config.retiredEnvironmentKeysSet(
                environment: [
                    "DARKBLOOM_ENGINE_V2": "1",
                    "DARKBLOOM_ENGINE_V2_MODELS": "qwen3*",
                ])
                == ["DARKBLOOM_ENGINE_V2", "DARKBLOOM_ENGINE_V2_MODELS"])
        // Empty values do not count as "set".
        #expect(
            EngineV2Config.retiredEnvironmentKeysSet(
                environment: ["DARKBLOOM_ENGINE_V2": ""]).isEmpty)
        // The v0.7.5 SSD offload tier RE-ADOPTED the legacy disk-budget and
        // ephemeral-KEK envs — they are live knobs again and must never be
        // WARN'd as retired (regression: the one-engine integration listed
        // them before the SSD tier merged).
        #expect(
            EngineV2Config.retiredEnvironmentKeysSet(
                environment: [
                    "DARKBLOOM_PREFIX_CACHE_DISK_GB": "20",
                    "DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1",
                ]).isEmpty)
    }

    @Test("refusal reasons classify construction errors")
    func refusalReasonClassification() {
        struct SomeError: Error {}
        #expect(EngineV2RefusalReason.classify(
            EngineV2ProductionError.noKVHeadroom) == .noKVHeadroom)
        #expect(EngineV2RefusalReason.classify(
            EngineV2ProductionError.unsupportedModel("Qwen3Model")) == .unsupportedModel)
        #expect(EngineV2RefusalReason.classify(SomeError()) == .engineInitFailed)
    }

    @Test("factory: healthy builder → v2 bridge + one INFO kv-backend event")
    func factoryBuilds() async throws {
        let telemetry = TelemetrySink()
        let bridge = try EngineV2Factory.makeBridge(
            modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(StubTokenizer()),
            eosTokenIds: [2],
            emitTelemetry: telemetry.callback(),
            makeEngine: {
                EngineV2Factory.ProductionBuild(
                    engine: ScriptedCBv2Engine(script: .manual),
                    fixedRequestBytes: 0,
                    kvBackendKind: .contiguous,
                    kvBackendFallbackReason: nil)
            }
        )
        #expect(await bridge.modelId == "gemma-4-26b-qat-4bit")
        #expect(await bridge.kvBackendKind == .contiguous)
        // Exactly one INFO event attributing the slot's serving KV backend
        // (fleet dashboards key off operation=engine_v2_kv_backend).
        let events = telemetry.events
        #expect(events.count == 1)
        #expect(events.first?.severity == .info)
        #expect(events.first?.fields?["operation"]?.description == "engine_v2_kv_backend")
        #expect(events.first?.fields?["reason"]?.description == "contiguous")
        #expect(events.first?.fields?["model"]?.description == "gemma-4-26b-qat-4bit")
    }

    @Test("factory bridge reserves exact resolved recurrent and MTP fixed bytes")
    func factoryUsesResolvedFixedRequestBytes() async throws {
        let bytesPerGeneration = 64_389_120
        let resolvedModes = [
            ("compact-k4", 4 * bytesPerGeneration),
            ("captured-k4", 6 * bytesPerGeneration),
        ]
        for (mode, fixedRequestBytes) in resolvedModes {
            let bridge = try EngineV2Factory.makeBridge(
                modelId: "qwen3.6-\(mode)",
                tokenizer: TokenizerHandle(StubTokenizer()),
                eosTokenIds: [2],
                kvBytesPerToken: 100,
                makeEngine: {
                    EngineV2Factory.ProductionBuild(
                        engine: ScriptedCBv2Engine(script: .manual),
                        fixedRequestBytes: fixedRequestBytes,
                        kvBackendKind: .contiguous,
                        kvBackendFallbackReason: nil)
                })
            #expect(await bridge.fixedRequestBytes == fixedRequestBytes)
            #expect(
                await bridge.requestReservationBytes(tokenCount: 2)
                    == fixedRequestBytes + 200,
                "shared-budget reservation drifted for \(mode)")
            await bridge.shutdown()
        }
    }

    @Test("factory: paged fallback rides the kv-backend event reason")
    func factoryFallbackTelemetry() throws {
        let telemetry = TelemetrySink()
        _ = try EngineV2Factory.makeBridge(
            modelId: "gpt-oss-20b",
            tokenizer: TokenizerHandle(StubTokenizer()),
            eosTokenIds: [2],
            emitTelemetry: telemetry.callback(),
            makeEngine: {
                EngineV2Factory.ProductionBuild(
                    engine: ScriptedCBv2Engine(script: .manual),
                    fixedRequestBytes: 0,
                    kvBackendKind: .contiguous,
                    kvBackendFallbackReason: "ineligible: layer 0 headDim 80")
            }
        )
        let events = telemetry.events
        #expect(events.count == 1)
        #expect(
            events.first?.fields?["reason"]?.description
                == "fallback:ineligible: layer 0 headDim 80")
    }

    @Test("factory: init failure THROWS + ERROR engine_v2_refusal telemetry (no fallback)")
    func factoryInitFailureRefusesLoudly() {
        struct InitFailure: Error {}
        let telemetry = TelemetrySink()
        #expect(throws: InitFailure.self) {
            _ = try EngineV2Factory.makeBridge(
                modelId: "gpt-oss-20b",
                tokenizer: TokenizerHandle(StubTokenizer()),
                eosTokenIds: [2],
                emitTelemetry: telemetry.callback(),
                makeEngine: { throw InitFailure() }
            )
        }
        let events = telemetry.events
        #expect(events.count == 1)
        #expect(events.first?.kind == .engineHealth)
        // ERROR, not WARN: with no legacy engine left a refusal must alarm.
        #expect(events.first?.severity == .error)
        #expect(events.first?.fields?["operation"]?.description == "engine_v2_refusal")
        #expect(events.first?.fields?["backend"]?.description == "engine_v2")
        #expect(events.first?.fields?["model"]?.description == "gpt-oss-20b")
        #expect(events.first?.fields?["reason"]?.description == "engine_init_failed")
        #expect(events.first?.fields?["error_class"]?.description.contains("InitFailure") == true)
        #expect(events.first?.fields?["error"]?.description.contains("InitFailure") == true)
    }

    @Test("factory: refusal reasons ride the telemetry for every classified failure")
    func factoryRefusalReasonsOnTelemetry() {
        let cases: [(any Error, String)] = [
            (EngineV2ProductionError.noKVHeadroom, "no_kv_headroom"),
            (EngineV2ProductionError.unsupportedModel("StubModel"), "unsupported_model"),
        ]
        for (error, expectedReason) in cases {
            let telemetry = TelemetrySink()
            #expect(throws: (any Error).self) {
                _ = try EngineV2Factory.makeBridge(
                    modelId: "gemma-4-26b-qat-4bit",
                    tokenizer: TokenizerHandle(StubTokenizer()),
                    eosTokenIds: [2],
                    emitTelemetry: telemetry.callback(),
                    makeEngine: { throw error }
                )
            }
            #expect(
                telemetry.events.first?.fields?["reason"]?.description == expectedReason,
                "reason for \(error)")
        }
    }

    @Test("supported set mirrors the makeProductionEngine switch (model_type keyed)")
    func supportedSetPredicate() {
        // The two CBv2-adapted production families.
        #expect(EngineV2SupportedModels.isSupported(modelType: "gpt_oss"))
        #expect(EngineV2SupportedModels.isSupported(modelType: "gemma4"))        // VLM wrapper
        #expect(EngineV2SupportedModels.isSupported(modelType: "gemma4_text"))   // text config
        #expect(EngineV2SupportedModels.isSupported(modelType: "GEMMA4_TEXT"))   // case-insensitive
        #expect(!EngineV2SupportedModels.isSupported(modelType: "gemma4_assistant_v2"))
        #expect(!EngineV2SupportedModels.isSupported(modelType: "gemma4_text_assistant"))
        // Everything else fails closed — including nil/empty and the
        // near-miss families that must never match by accident.
        #expect(!EngineV2SupportedModels.isSupported(modelType: nil))
        #expect(!EngineV2SupportedModels.isSupported(modelType: ""))
        #expect(!EngineV2SupportedModels.isSupported(modelType: "gemma3"))
        #expect(!EngineV2SupportedModels.isSupported(modelType: "gemma"))
        #expect(!EngineV2SupportedModels.isSupported(modelType: "qwen3"))
        #expect(!EngineV2SupportedModels.isSupported(modelType: "llama"))
    }

    @Test("backend config: engine_v2 still parses (retired, surfaced); concurrency keys decode")
    func backendConfigKeys() throws {
        let decoder = JSONDecoder()
        // The retired key must still DECODE so old provider.toml files load
        // (startup warns off retiredKeysPresent); the field itself is gone.
        let off = try decoder.decode(
            BackendSettings.self,
            from: Data(#"{"engine_v2": false}"#.utf8)
        )
        #expect(off.retiredKeysPresent == ["engine_v2"])
        // New concurrency keys: default 4 as of v0.8.1 (the contiguous
        // batch-curve knee — see ConfigTests), per-model override map.
        let absent = try decoder.decode(BackendSettings.self, from: Data(#"{}"#.utf8))
        #expect(absent.engineV2MaxConcurrent == BackendSettings.defaultEngineV2MaxConcurrent)
        #expect(absent.engineV2MaxConcurrentByModel.isEmpty)
        let configured = try decoder.decode(
            BackendSettings.self,
            from: Data(#"""
                {"engine_v2_max_concurrent": 6,
                 "engine_v2_max_concurrent_by_model": {"gemma-4-26b-qat-4bit": 2}}
                """#.utf8)
        )
        #expect(configured.engineV2MaxConcurrent == 6)
        #expect(configured.engineV2MaxConcurrentByModel == ["gemma-4-26b-qat-4bit": 2])
    }

    @Test("TOML: engine_v2_max_concurrent + per-model map parse from provider.toml")
    func tomlConcurrencyKeys() {
        let toml = """
            [provider]
            name = "cfg-test"

            [backend]
            engine_v2_max_concurrent = 6

            [backend.engine_v2_max_concurrent_by_model]
            "gemma-4-26b-qat-4bit" = 2
            "gpt-oss-20b" = 8
            """
        let config = ConfigManager.parse(toml)
        #expect(config.backend.engineV2MaxConcurrent == 6)
        #expect(config.backend.engineV2MaxConcurrentByModel == [
            "gemma-4-26b-qat-4bit": 2, "gpt-oss-20b": 8,
        ])
        // Missing keys use the shared v0.8.1 default. A pre-v0.8.0 file
        // instead carries a serialized `= 4`, covered in ConfigTests.
        let defaults = ConfigManager.parse("[provider]\nname = \"cfg-test\"\n")
        #expect(defaults.backend.engineV2MaxConcurrent == BackendSettings.defaultEngineV2MaxConcurrent)
        #expect(defaults.backend.engineV2MaxConcurrentByModel.isEmpty)
    }

    @Test("concurrency clamp: [1, 8] product ceiling")
    func concurrencyClamp() {
        #expect(ProviderLoop.clampEngineV2Concurrency(0) == 1)
        #expect(ProviderLoop.clampEngineV2Concurrency(1) == 1)
        #expect(ProviderLoop.clampEngineV2Concurrency(4) == 4)
        #expect(ProviderLoop.clampEngineV2Concurrency(8) == 8)
        #expect(ProviderLoop.clampEngineV2Concurrency(24) == 8)
        #expect(ProviderLoop.clampEngineV2Concurrency(UInt64.max) == 8)
    }
}

// MARK: - Shutdown

@Suite("EngineV2 bridge shutdown")
struct EngineV2ShutdownTests {
    @Test("shutdown drains through the engine")
    func shutdownForwards() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        await bridge.shutdown()
        #expect(engine.shutdownCalls == 1)
    }
}

// MARK: - Shared-budget KV accounting (fix #2)

/// Deterministic shared budgets driven by SCRIPTED memory snapshots (never
/// the real machine's memory) — live-isolated per the testing rules.
private enum TestBudgets {
    /// A budget with plenty of headroom: 8 GiB box, nothing used.
    /// Effective cap = min(0.9 × 8 GiB, 8 GiB − 2 GiB) = 6 GiB.
    static func ample() -> GlobalKVCacheBudget {
        let gib: UInt64 = 1024 * 1024 * 1024
        return GlobalKVCacheBudget(
            capFraction: 0.9,
            activationReserveBytes: 0,
            memorySnapshot: {
                .init(total: 8 * gib, active: 0, cache: 0, systemAvailable: 8 * gib)
            })
    }

    /// A budget with ZERO headroom: everything under the cap already used.
    static func exhausted() -> GlobalKVCacheBudget {
        let gib: UInt64 = 1024 * 1024 * 1024
        return GlobalKVCacheBudget(
            capFraction: 0.9,
            activationReserveBytes: 0,
            memorySnapshot: {
                .init(total: 8 * gib, active: 8 * gib, cache: 0, systemAvailable: 0)
            })
    }
}

@Suite("EngineV2 shared-budget KV accounting")
struct EngineV2SharedBudgetTests {

    @Test("an in-flight v2 request reserves its worst-case KV in the shared budget, released on finish")
    func recordsAndReleasesReservation() async {
        // Manual script so the request stays in-flight until we drive the terminal.
        let engine = ScriptedCBv2Engine(script: .manual)
        let budget = TestBudgets.ample()
        // 4000 B/token × (5 prompt + 16 maxTokens) = 84_000 bytes.
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000, kvBudget: budget)
        #expect(await budget.outstandingReservedBytes() == 0)

        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5],
            request: makeRequest(maxTokens: 16),
            requestId: "req-acct-1")
        // No-gap invariant: the reservation is taken atomically WITH (in fact
        // strictly before) engine admission, so it is already visible the
        // instant submit returns — before the pump task runs and before the
        // stream is consumed. No polling: a concurrent model-load gate can
        // never observe zero in the window between engine admission and the
        // pump starting.
        #expect(await budget.outstandingReservedBytes() == 84_000)
        // Consume the stream on a separate task so the pump runs to terminal.
        let consumer = Task { await record(stream) }

        // Terminal → the reservation is released.
        engine.manualContinuation?.yield(
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)))
        engine.manualContinuation?.finish()
        _ = await consumer.value
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("teardown without a terminal still releases the reservation")
    func teardownReleasesReservation() async {
        // A stream that yields no terminal, then closes (engine torn down).
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "partial", tokens: [10], logprobs: nil)
        ]))
        let budget = TestBudgets.ample()
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000, kvBudget: budget)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5],
            request: makeRequest(maxTokens: 16),
            requestId: "req-acct-2"))
        // The stream closed without a terminal — the pump's teardown path
        // must still have released the reservation.
        #expect(await budget.outstandingReservedBytes() == 0)
        let counters = await bridge._testCounters()
        #expect(counters.active == 0)
    }

    @Test("no reservation when kvBytesPerToken is unknown (0)")
    func noReservationWhenRateUnknown() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let budget = TestBudgets.ample()
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 0, kvBudget: budget)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8),
            requestId: "req-acct-3")
        let consumer = Task { await record(stream) }
        // Give the pump time to run; with an unknown rate nothing is recorded.
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await budget.outstandingReservedBytes() == 0)
        engine.manualContinuation?.yield(
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 3, completionTokens: 0)))
        engine.manualContinuation?.finish()
        _ = await consumer.value
    }

    @Test("shared-budget gate: exhausted pool rejects as capacity BEFORE the engine sees the request")
    func sharedBudgetGateRejectsBeforeEngine() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let budget = TestBudgets.exhausted()
        let telemetry = TelemetrySink()
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: 4000,
            kvBudget: budget,
            telemetry: telemetry)
        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5],
            request: makeRequest(maxTokens: 16),
            requestId: "req-gate-1"))
        // Single canonical capacity error (5 prompt + 16 max = 21 tokens).
        #expect(events == [.error(
            "token_budget_exhausted: request requires 21 tokens "
                + "but the shared KV budget has no headroom")])
        // The gate fired BEFORE submission: the engine never saw the request,
        // and no bookkeeping leaked.
        #expect(engine.submitted.isEmpty)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(!telemetry.events.contains {
            $0.fields?["operation"]?.description == "prefix_cache_replay"
        })
        let counters = await bridge._testCounters()
        #expect(counters.active == 0)
        // Classified exactly like the legacy KV-reserve rejection: retryable
        // capacity (→ 429/503 upstream), so the coordinator reroutes.
        if case .error(let message)? = events.first {
            let classified = MultiModelBatchSchedulerEngineError.fromSchedulerMessage(message)
            #expect(classified == .tokenBudgetExhausted(message))
        }
    }

    @Test("shared-budget gate: another request's live reservation blocks a worst case that no longer fits")
    func sharedBudgetGateSeesOtherLiveReservations() async {
        // A pool with exactly 200_000 bytes of live headroom: 3 GiB box at
        // capFraction 1.0 ⇒ effective cap = 3 GiB − 2 GiB OS floor = 1 GiB;
        // MLX usage pinned 200_000 bytes below that cap.
        let budget = GlobalKVCacheBudget(
            capFraction: 1.0,
            activationReserveBytes: 0,
            memorySnapshot: {
                let gib: UInt64 = 1024 * 1024 * 1024
                return .init(
                    total: 3 * gib, active: gib - 200_000, cache: 0,
                    systemAvailable: 200_000)
            })
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000, kvBudget: budget)
        // First request: 21 tokens × 4000 = 84_000 bytes — fits.
        let first = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(maxTokens: 16),
            requestId: "req-gate-a")
        #expect(engine.submitted.count == 1)
        // Second identical worst case would need another 84_000 with only
        // 116_000 left… fits. Third does not (232_000 > 200_000).
        let second = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(maxTokens: 16),
            requestId: "req-gate-b")
        #expect(engine.submitted.count == 2)
        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(maxTokens: 16),
            requestId: "req-gate-c"))
        #expect(engine.submitted.count == 2)  // third never reached the engine
        if case .error(let message)? = events.first {
            #expect(message.hasPrefix("token_budget_exhausted:"))
        } else {
            Issue.record("expected a capacity error, got \(events)")
        }
        withExtendedLifetime((first, second)) {}
        await bridge.shutdown()
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("degenerate maxTokens <= 0 skips the gate (engine finishes it without KV)")
    func degenerateRequestSkipsGate() async {
        // Even on an EXHAUSTED pool, a request that can allocate no KV must
        // not be capacity-rejected by the gate — the engine's own degenerate
        // path finishes it immediately (immediate .length terminal).
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(reason: .length, usage: CBv2Usage(promptTokens: 3, completionTokens: 0))
        ]))
        let budget = TestBudgets.exhausted()
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000, kvBudget: budget)
        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 0),
            requestId: "req-degenerate"))
        // Reached the engine (no gate rejection), reserved nothing.
        #expect(engine.submitted.count == 1)
        #expect(events == [.info(prompt: 3, completion: 0)])
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("engine rejection after the gate releases the shared reservation")
    func engineRejectionReleasesSharedReservation() async {
        let engine = ScriptedCBv2Engine(
            script: .throwOnSubmit(
                CBv2KVError.capacityExhausted(needed: 5120, available: 1024)))
        let budget = TestBudgets.ample()
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000, kvBudget: budget)
        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5],
            request: makeRequest(maxTokens: 16),
            requestId: "req-gate-2"))
        // The engine's own rejection surfaced (its private ledger stays
        // authoritative for its slot)…
        #expect(events == [.error(
            "token_budget_exhausted: request requires 5120 tokens but only 1024 available")])
        // …and the shared reservation taken by the gate was rolled back, so
        // a rejected request can never pin shared headroom.
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("native rate is reserved on cache miss, disabled cache, and staged hit exactly once")
    func nativeRateCoversEveryCacheStateWithoutDoubleReservation() async throws {
        let parent = try SSDTestDirectory.parent()
            .appendingPathComponent("bridge-native-states-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let budget = TestBudgets.ample()
        let fixture = try await makeBridgeStagedCache(parent: parent, budget: budget)
        defer { fixture.cache.close() }
        let engine = ScriptedCBv2Engine(script: .manual)
        let nativeRate = 4_000
        let requestBytes = UInt64(nativeRate * (fixture.prompt.count + 1))
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: nativeRate,
            kvBudget: budget,
            ssdPrefixCache: fixture.cache)

        let missPrompt = fixture.prompt.map { $0 + 10_000 }
        let miss = await bridge.submitTokenized(
            promptTokens: missPrompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-native-miss",
            cacheScope: "scope")
        #expect(fixture.cache.bytesInUse == 0)
        #expect(await budget.outstandingReservedBytes() == requestBytes)
        engine.manualContinuation?.yield(.finished(
            reason: .stop,
            usage: CBv2Usage(promptTokens: missPrompt.count, completionTokens: 0)))
        engine.manualContinuation?.finish()
        _ = await record(miss)
        #expect(await budget.outstandingReservedBytes() == 0)

        let disabled = await bridge.submitTokenized(
            promptTokens: fixture.prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-native-disabled",
            cacheScope: "scope",
            cacheEnabled: false)
        #expect(fixture.cache.bytesInUse == 0)
        #expect(await budget.outstandingReservedBytes() == requestBytes)
        engine.manualContinuation?.yield(.finished(
            reason: .stop,
            usage: CBv2Usage(promptTokens: fixture.prompt.count, completionTokens: 0)))
        engine.manualContinuation?.finish()
        _ = await record(disabled)
        #expect(await budget.outstandingReservedBytes() == 0)

        let staged = await bridge.submitTokenized(
            promptTokens: fixture.prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-native-staged",
            cacheScope: "scope")
        let stagedBytes = fixture.cache.bytesInUse
        #expect(stagedBytes > 0)
        #expect(
            await budget.outstandingReservedBytes()
                == requestBytes + UInt64(stagedBytes),
            "staging and the native request span are each reserved exactly once")
        engine.manualContinuation?.yield(.finished(
            reason: .stop,
            usage: CBv2Usage(promptTokens: fixture.prompt.count, completionTokens: 0)))
        engine.manualContinuation?.finish()
        _ = await record(staged)
        #expect(await waitForBudgetRelease(budget))
        #expect(fixture.cache.bytesInUse == 0)
    }

    @Test("bridge records terminal saved-prefill truth exactly once")
    func terminalSavedPrefillUpdatesSSDStats() async throws {
        let parent = try SSDTestDirectory.parent()
            .appendingPathComponent("bridge-terminal-saved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let budget = TestBudgets.ample()
        let fixture = try await makeBridgeStagedCache(parent: parent, budget: budget)
        defer { fixture.cache.close() }
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .stop,
                usage: CBv2Usage(
                    promptTokens: fixture.prompt.count,
                    completionTokens: 0,
                    prefixCacheOutcome: .hit,
                    prefixCacheMatchedTokens: 64,
                    prefixCachePrefillTokensSaved: 7))
        ]))
        let bridge = makeBridge(
            engine: engine,
            ssdPrefixCache: fixture.cache)

        _ = await record(await bridge.submitTokenized(
            promptTokens: fixture.prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-terminal-saved",
            cacheScope: "scope",
            cacheEnabled: false))
        #expect(fixture.cache.stats().tokensSaved == 7)
    }

    @Test("native request byte multiplication overflow rejects before engine submission")
    func nativeRateOverflowRejectsRequest() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let budget = TestBudgets.ample()
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: Int.max,
            kvBudget: budget)
        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: [1],
            request: makeRequest(maxTokens: 1),
            requestId: "req-native-overflow"))
        #expect(engine.submitted.isEmpty)
        #expect(events == [.error(
            "token_budget_exhausted: request requires 2 tokens "
                + "but the shared KV budget has no headroom")])
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("prompt plus max-token overflow rejects before cache staging")
    func tokenCountOverflowRejectsBeforeStaging() async throws {
        let parent = try SSDTestDirectory.parent()
            .appendingPathComponent("bridge-token-overflow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let budget = TestBudgets.ample()
        let fixture = try await makeBridgeStagedCache(parent: parent, budget: budget)
        defer { fixture.cache.close() }
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: 4_000,
            kvBudget: budget,
            ssdPrefixCache: fixture.cache)

        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: fixture.prompt,
            request: makeRequest(maxTokens: Int.max),
            requestId: "req-token-overflow",
            cacheScope: "scope"))
        #expect(events == [.error("token_budget_exhausted: request token count overflow")])
        #expect(engine.submitted.isEmpty)
        #expect(fixture.cache.stats().stages == 0)
        #expect(await waitForBudgetRelease(budget))
        #expect(fixture.cache.bytesInUse == 0)
    }

    @Test("SSD staging never false-rejects a request that fits cold at the exact boundary")
    func stagingFallsBackToColdReservation() async throws {
        let parent = try SSDTestDirectory.parent()
            .appendingPathComponent("bridge-stage-boundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let kvBytesPerToken = 1_000_000
        let worstCaseTokens = 66  // 65 prompt + 1 completion
        let coldBytes = UInt64(kvBytesPerToken * worstCaseTokens)
        let gib: UInt64 = 1_073_741_824
        let budget = GlobalKVCacheBudget(
            capFraction: 1.0,
            activationReserveBytes: 0,
            memorySnapshot: {
                .init(
                    total: 3 * gib,
                    active: gib - coldBytes,
                    cache: 0,
                    systemAvailable: coldBytes)
            })
        let fixture = try await makeBridgeStagedCache(parent: parent, budget: budget)
        defer { fixture.cache.close() }
        let engine = ScriptedCBv2Engine(script: .manual)
        let telemetry = TelemetrySink()
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: kvBytesPerToken,
            kvBudget: budget,
            ssdPrefixCache: fixture.cache,
            telemetry: telemetry)
        let signal = EngineV2RequestUsageSignal()

        let stream = await bridge.submitTokenized(
            promptTokens: fixture.prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-stage-boundary",
            cacheScope: "scope",
            usageSignal: signal)

        #expect(engine.submitted.count == 1, "cold-fit request must reach the engine")
        #expect(engine.submitted.first?.prefixCacheReceiptID != nil)
        #expect(fixture.cache.bytesInUse == 0, "optional staging must be abandoned before retry")
        #expect(await budget.outstandingReservedBytes() == coldBytes)
        #expect(telemetry.events.contains {
            $0.fields?["reason"]?.description == "shared_kv_capacity"
                && $0.fields?["prefix_cold_fallback"]?.description == "true"
        })

        let consumer = Task { await record(stream) }
        engine.manualContinuation?.yield(.finished(
            reason: .stop,
            usage: CBv2Usage(
                promptTokens: fixture.prompt.count,
                completionTokens: 0,
                prefixCacheOutcome: .miss)))
        engine.manualContinuation?.finish()
        _ = await consumer.value
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("native-width rate rejects staged-to-cold fallback before over-admission")
    func nativeWidthRefusalRejectsRequest() async throws {
        let parent = try SSDTestDirectory.parent()
            .appendingPathComponent("bridge-native-width-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let nominalKVBytesPerToken = 1_000_000
        let nativeKVBytesPerToken = nominalKVBytesPerToken + 16
        let worstCaseTokens = 66
        let nominalBytes = UInt64(nominalKVBytesPerToken * worstCaseTokens)
        let gib: UInt64 = 1_073_741_824
        let budget = GlobalKVCacheBudget(
            capFraction: 1.0,
            activationReserveBytes: 0,
            memorySnapshot: {
                .init(
                    total: 3 * gib,
                    active: gib - nominalBytes,
                    cache: 0,
                    systemAvailable: nominalBytes)
            })
        let fixture = try await makeBridgeStagedCache(parent: parent, budget: budget)
        defer { fixture.cache.close() }
        let engine = ScriptedCBv2Engine(script: .manual)
        let telemetry = TelemetrySink()
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: nativeKVBytesPerToken,
            kvBudget: budget,
            ssdPrefixCache: fixture.cache,
            telemetry: telemetry)

        let (events, _) = await record(await bridge.submitTokenized(
            promptTokens: fixture.prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-native-width",
            cacheScope: "scope"))
        #expect(engine.submitted.isEmpty)
        #expect(events == [.error(
            "token_budget_exhausted: request requires \(worstCaseTokens) tokens "
                + "but the shared KV budget has no headroom")])
        #expect(fixture.cache.bytesInUse == 0)
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(telemetry.events.contains {
            $0.fields?["reason"]?.description == "shared_kv_capacity"
                && $0.fields?["prefix_capacity_refusal"]?.description == "true"
        })
    }
}

@Suite("EngineV2 lookup receipt terminal coverage")
struct EngineV2LookupReceiptCoverageTests {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheLookupResult] = []

        func append(_ value: PrefixCacheLookupResult) {
            lock.withLock { values.append(value) }
        }

        var snapshot: [PrefixCacheLookupResult] { lock.withLock { values } }
    }

    private func signal(_ box: Box) -> EngineV2RequestUsageSignal {
        EngineV2RequestUsageSignal(onLookupResolved: box.append)
    }

    @Test("shared-budget rejection emits exactly one final lookup receipt")
    func sharedBudgetRejection() async {
        let box = Box()
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: 4_000,
            kvBudget: TestBudgets.exhausted())
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(maxTokens: 8),
            requestId: "receipt-shared-reject",
            cacheEnabled: true,
            usageSignal: signal(box)))
        #expect(box.snapshot.count == 1)
        #expect(box.snapshot.first?.outcome == .skippedCapacity)
        #expect(box.snapshot.first?.tier == .memory)
        #expect(engine.submitted.isEmpty)
    }

    @Test("engine submit rejection emits exactly one final lookup receipt")
    func engineSubmitRejection() async {
        let box = Box()
        let engine = ScriptedCBv2Engine(script: .throwOnSubmit(
            CBv2KVError.capacityExhausted(needed: 10, available: 1)))
        let bridge = makeBridge(engine: engine)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(maxTokens: 8),
            requestId: "receipt-engine-reject",
            cacheEnabled: true,
            usageSignal: signal(box)))
        #expect(box.snapshot.count == 1)
        #expect(box.snapshot.first?.outcome == .skippedCapacity)
    }

    @Test("teardown without finished emits exactly one final lookup receipt")
    func teardownWithoutFinished() async {
        let box = Box()
        let engine = ScriptedCBv2Engine(script: .stream([
            .delta(text: "partial", tokens: [1], logprobs: nil)
        ]))
        let bridge = makeBridge(engine: engine)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(maxTokens: 8),
            requestId: "receipt-teardown",
            cacheEnabled: true,
            usageSignal: signal(box)))
        #expect(box.snapshot.count == 1)
        #expect(box.snapshot.first?.outcome == .skippedPolicy)
    }

    @Test("cache-disabled path emits once even when terminal usage follows")
    func cacheDisabled() async {
        let box = Box()
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .stop,
                usage: CBv2Usage(promptTokens: 3, completionTokens: 0))
        ]))
        let bridge = makeBridge(engine: engine)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: makeRequest(maxTokens: 8),
            requestId: "receipt-disabled",
            cacheEnabled: false,
            usageSignal: signal(box)))
        #expect(box.snapshot.count == 1)
        #expect(box.snapshot.first?.outcome == .skippedPolicy)
    }

    @Test("resident preflight skips equal or shorter SSD matches and stages longer ones")
    func residentPreflightOrdersMemoryBeforeSSD() async throws {
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("bridge-l1-l2-\(UUID().uuidString)", isDirectory: true)
        let root = parent.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: parent, modelRoot: root)
        defer { try? FileManager.default.removeItem(at: parent) }
        let layerKinds = [
            CBv2LayerKind(attention: .full, headDim: 4, kvHeads: 1, queryHeads: 1)
        ]
        let kek = SymmetricKey(size: .bits256)
        let cache = SSDPrefixCache(
            config: .init(
                modelId: "bridge-l1-l2-model",
                promptContractID: "bridge-l1-l2-contract",
                weightHash: "bridge-l1-l2-weight",
                blockSize: 8,
                adoptionBoundTokens: 0,
                layoutEpoch: SSDBlockStore.layoutEpoch(
                    blockSize: 8, layerKinds: layerKinds),
                root: root,
                dedicatedRoot: parent,
                ttlSeconds: 900,
                minEffectiveTokens: 8,
                maxStageBytes: 1 << 20,
                maxStageMillis: 10_000,
                nowSeconds: { 10_000 }),
            kekKey: kek,
            kvBudget: nil,
            diskBudget: SSDDiskBudget(),
            maxWriteBytesPerDay: 0,
            diskBudgetBytes: { 1 << 20 })
        defer { cache.close() }
        let prompt = Array(0 ... 64)

        let residentEngine = ScriptedCBv2Engine(
            script: .stream([
                .finished(
                    reason: .stop,
                    usage: CBv2Usage(
                        promptTokens: prompt.count,
                        completionTokens: 0,
                        prefixCacheOutcome: .adoptionFailed)),
            ]),
            residentCandidate: CBv2ResidentPrefixCandidate(
                matchedTokens: 64,
                prefillTokensSaved: 64))
        let residentSignal = EngineV2RequestUsageSignal()
        _ = await record(await makeBridge(
            engine: residentEngine,
            ssdPrefixCache: cache
        ).submitTokenized(
            promptTokens: prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-resident-stale",
            cacheScope: "scope",
            usageSignal: residentSignal))

        #expect(residentEngine.residentCandidateRequests.count == 1)
        #expect(residentEngine.submitted.first?.prefixCacheReceiptID != nil,
            "the skipped read must not disable terminal SSD donation")
        #expect(cache.bytesInUse == 0)
        let staleResult = try #require(residentSignal.lookupResult)
        #expect(staleResult.outcome == .skippedPolicy)
        #expect(staleResult.tier == .memory,
            "a stale advisory is an L1 race, not an invented SSD miss")
        #expect(staleResult.stageMs == nil)
        #expect(staleResult.promptAnchor == nil)

        let l2Engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .stop,
                usage: CBv2Usage(
                    promptTokens: prompt.count,
                    completionTokens: 0,
                    prefixCacheOutcome: .miss)),
        ]))
        let l2Signal = EngineV2RequestUsageSignal()
        _ = await record(await makeBridge(
            engine: l2Engine,
            ssdPrefixCache: cache
        ).submitTokenized(
            promptTokens: prompt,
            request: makeRequest(maxTokens: 1),
            requestId: "req-l2-miss",
            cacheScope: "scope",
            usageSignal: l2Signal))

        #expect(l2Engine.residentCandidateRequests.count == 1)
        #expect(cache.bytesInUse == 0)
        let l2Result = try #require(l2Signal.lookupResult)
        #expect(l2Result.outcome == .missAbsent)
        #expect(l2Result.tier == .ssd)
        #expect(l2Result.stageMs != nil,
            "stage timing proves an L1 miss fell through to the SSD probe")
        #expect(l2Result.promptAnchor?.tokenCount == 64,
            "the SSD probe must retain content-free prompt evidence")

        // Malformed indexed files prove equal/shorter SSD matches do no I/O,
        // while a longer match reaches the parser and rejects corruption
        // before any reuse. Missing files would exercise absence instead.
        let hasher = CBv2BlockHasher(
            blockSize: 8, promptContractID: "bridge-l1-l2-contract", scopeID: "scope")
        let keys = SSDLookupKeys(kek: kek)
        for hash in hasher.chainHashes(tokens: prompt).prefix(6) {
            let tag = keys.tag16(chainHash: hash, cacheSalt: "scope")
            let file = SSDBlockStore.fileURL(root: root, tag16Hex: tag.hexString)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                   withIntermediateDirectories: true)
            try Data(repeating: 0, count: 100).write(to: file)
            cache.index.insert(
                tag16: tag,
                fileBytes: 100, lastAccess: 10_000)
        }
        for residentSaved in [64, 48, 16] {
            let engine = ScriptedCBv2Engine(
                script: .stream([
                    .finished(reason: .stop, usage: CBv2Usage(
                        promptTokens: prompt.count, completionTokens: 0,
                        prefixCacheOutcome: .miss)),
                ]),
                residentCandidate: CBv2ResidentPrefixCandidate(
                    matchedTokens: residentSaved, prefillTokensSaved: residentSaved))
            let signal = EngineV2RequestUsageSignal()
            _ = await record(await makeBridge(engine: engine, ssdPrefixCache: cache).submitTokenized(
                promptTokens: prompt, request: makeRequest(maxTokens: 1),
                requestId: "tier-choice-\(residentSaved)", cacheScope: "scope", usageSignal: signal))
            let result = try #require(signal.lookupResult)
            if residentSaved >= 48 {
                #expect(result.stageMs == nil)
                #expect(cache.stats().corruptDropped == 0)
                #expect(cache.index.count == 6)
            } else {
                #expect(result.stageMs != nil)
                #expect(result.outcome == .missCorrupt)
                #expect(cache.stats().corruptDropped == 1)
            }
            #expect(cache.bytesInUse == 0)
        }

    }
}

// MARK: - Hardening (request-id validation, id overflow, pump lifecycle)

@Suite("EngineV2 bridge hardening")
struct EngineV2HardeningTests {

    @Test("request-id validation: nil / empty / over-long / control chars → fresh id (fix #4)")
    func requestIdValidation() {
        // Valid ids pass through verbatim.
        #expect(EngineV2Bridge.isValidRequestId("req-abc123"))
        #expect(EngineV2Bridge.isValidRequestId(String(repeating: "a", count: 256)))
        #expect(EngineV2Bridge.normalizedRequestId("req-coord-1") == "req-coord-1")
        // Invalid ids are rejected and replaced with a generated one.
        #expect(!EngineV2Bridge.isValidRequestId(""))
        #expect(!EngineV2Bridge.isValidRequestId(String(repeating: "a", count: 257)))
        #expect(!EngineV2Bridge.isValidRequestId("req\u{0}embedded-nul"))
        #expect(!EngineV2Bridge.isValidRequestId("req\u{7f}del"))
        #expect(!EngineV2Bridge.isValidRequestId("line\nbreak"))
        // nil and each invalid form normalize to a fresh, valid `req-…` id.
        for bad in [nil, "", "line\nbreak", String(repeating: "z", count: 300)] {
            let normalized = EngineV2Bridge.normalizedRequestId(bad)
            #expect(normalized.hasPrefix("req-"))
            #expect(EngineV2Bridge.isValidRequestId(normalized))
        }
    }

    @Test("a malformed request-id is normalized before it becomes a cancel handle")
    func malformedIdNormalizedInSubmit() async {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        // Submit with a control-char id: the bridge must NOT key its state on it.
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(), requestId: "bad\u{0}id")
        // The raw malformed id maps to nothing (a fresh id was minted).
        #expect(await bridge._testEngineRequestId(for: "bad\u{0}id") == nil)
        // Exactly one request is live under the normalized id.
        let counters = await bridge._testCounters()
        #expect(counters.active == 1)
        withExtendedLifetime(stream) {}
    }

    @Test("shutdown cancels live pump tasks and releases their reservations (fix #7)")
    func shutdownCancelsLivePumps() async {
        // A manual engine keeps the request in-flight (stream never finishes)
        // so the pump is parked on `for await`. Shutdown must cancel it.
        let engine = ScriptedCBv2Engine(script: .manual)
        let budget = TestBudgets.ample()
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 4000, kvBudget: budget)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(maxTokens: 16),
            requestId: "req-live-1")
        // Reservation is recorded synchronously with admission (no poll), and
        // the pump task is tracked for shutdown.
        #expect(await budget.outstandingReservedBytes() == 84_000)
        #expect(await bridge._testLivePumpCount() == 1)
        let consumer = Task { await record(stream) }

        await bridge.shutdown()
        #expect(engine.shutdownCalls == 1)
        // The cancelled pump unwinds (AsyncStream.next() returns nil under
        // cancellation → teardown path), releasing its reservation and
        // clearing its task handle.
        _ = await consumer.value
        for _ in 0..<200 where await bridge._testLivePumpCount() != 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await bridge._testLivePumpCount() == 0)
        #expect(await budget.outstandingReservedBytes() == 0)
    }

    @Test("nextRawId uses wrapping increment (fix #5)")
    func nextRawIdWraps() async {
        // A stream engine so each submit runs to a terminal and self-clears,
        // letting the same provider id be reused across submits.
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 1, completionTokens: 0))
        ]))
        let bridge = makeBridge(engine: engine)
        // Two sequential submits mint two distinct engine ids (raw 1, 2).
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1], request: makeRequest(), requestId: "r1"))
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1], request: makeRequest(), requestId: "r2"))
        #expect(engine.submitted.count == 2)
        #expect(engine.submitted[0].id == CBv2RequestID(1))
        #expect(engine.submitted[1].id == CBv2RequestID(2))
    }
}

// MARK: - Seeded sampling reproducibility (stable engine ids)

/// STOCHASTIC sampler stub: emitted tokens are a pure function of
/// (sampling.seed, random stream, stepIndex), where the stream is
/// `sampling.randomStream` or else request.id.raw — the exact key shape the real
/// v2 sampler uses (`SamplerV2.mix`) — so these tests prove end-to-end that
/// seeded outputs reproduce iff the bridge hands the engine a stable stream.
private final class StochasticScriptedEngine: CBv2Engine, @unchecked Sendable {
    private let lock = NSLock()
    private var _submitted: [CBv2Request] = []
    var submitted: [CBv2Request] { lock.withLock { _submitted } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        lock.withLock { _submitted.append(request) }
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        for step in 0..<4 {
            let key = Self.mix(
                seed: request.sampling.seed ?? 0,
                id: request.sampling.randomStream ?? request.id.raw, step: UInt64(step))
            let token = Int(key % 50_000)
            continuation.yield(.delta(text: "t\(token) ", tokens: [token], logprobs: nil))
        }
        continuation.yield(.finished(
            reason: .stop,
            usage: CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: 4)))
        continuation.finish()
        return stream
    }

    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
            kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}

    /// Same mixing family as the engine sampler's keyed RNG.
    static func mix(seed: UInt64, id: UInt64, step: UInt64) -> UInt64 {
        func splitmix(_ x: UInt64) -> UInt64 {
            var z = x &+ 0x9E37_79B9_7F4A_7C15
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        return splitmix(splitmix(splitmix(seed) ^ id) ^ step)
    }
}

private final class ReceiptNonceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(nonce: String, result: PrefixCacheReadyResult) {
        lock.withLock { values.append("\(nonce):\(result.readyTokens)") }
    }

    var snapshot: [String] { lock.withLock { values } }

    func waitForCount(_ count: Int, timeout: Duration = .seconds(10)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if snapshot.count >= count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return snapshot.count >= count
    }
}

@Suite("EngineV2 seeded sampling reproducibility")
struct EngineV2SeededSamplingTests {

    private func chunks(_ events: [RecordedEvent]) -> [String] {
        events.compactMap {
            if case .chunk(let text) = $0 { return text }
            return nil
        }
    }

    @Test("same seed + same prompt reproduce identical output across submissions")
    func seededOutputReproduces() async {
        let engine = StochasticScriptedEngine()
        let bridge = makeBridge(engine: engine)
        let prompt = [11, 22, 33]

        let (first, _) = await record(await bridge.submitTokenized(
            promptTokens: prompt, request: makeRequest(maxTokens: 8, seed: 42),
            requestId: "req-seed-1"))
        // Interleave an UNRELATED request so the monotonic counter moves —
        // the regression this fix targets: seeded output must not depend on
        // prior traffic.
        _ = await record(await bridge.submitTokenized(
            promptTokens: [9, 9, 9], request: makeRequest(maxTokens: 8),
            requestId: "req-noise"))
        let (second, _) = await record(await bridge.submitTokenized(
            promptTokens: prompt, request: makeRequest(maxTokens: 8, seed: 42),
            requestId: "req-seed-2"))

        #expect(!chunks(first).isEmpty)
        #expect(chunks(first) == chunks(second))
        // The engine saw the SAME stable id on both seeded submissions —
        // that is what keys the RNG stream — and it carries the seeded tag.
        #expect(engine.submitted.count == 3)
        #expect(engine.submitted[0].id == engine.submitted[2].id)
        #expect(engine.submitted[0].id.raw & EngineV2Bridge.seededIdTagBit != 0)
    }

    @Test("sequential identical seeded requests keep receipt callbacks and cleanup isolated")
    func seededReceiptIdentityIsIndependent() async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let parent = try SSDTestDirectory.parent().appendingPathComponent(
            "bridge-receipt-\(UUID().uuidString)", isDirectory: true)
        let root = parent.appendingPathComponent("aaaaaaaaaaaa", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let layerKinds = [
            CBv2LayerKind(attention: .full, headDim: 4, kvHeads: 1, queryHeads: 1)
        ]
        let cache = SSDPrefixCache(
            config: .init(
                modelId: "receipt-model",
                promptContractID: "receipt-contract",
                weightHash: "receipt-weight",
                blockSize: 8,
                adoptionBoundTokens: 0,
                layoutEpoch: SSDBlockStore.layoutEpoch(
                    blockSize: 8, layerKinds: layerKinds),
                root: root,
                ttlSeconds: 900,
                minEffectiveTokens: 8,
                maxStageBytes: 1 << 20,
                maxStageMillis: 10_000,
                nowSeconds: { 10_000 }),
            kekKey: SymmetricKey(size: .bits256),
            kvBudget: nil,
            diskBudget: SSDDiskBudget(),
            maxWriteBytesPerDay: 0,
            diskBudgetBytes: { 1 << 20 })
        defer { cache.close() }

        let engine = StochasticScriptedEngine()
        let bridge = makeBridge(engine: engine, ssdPrefixCache: cache)
        let callbackBox = ReceiptNonceBox()
        let prompt = [11, 22, 33]
        let request = makeRequest(maxTokens: 8, seed: 42)

        let signalA = EngineV2RequestUsageSignal(onCacheReady: { result in
            callbackBox.append(nonce: "nonce-a", result: result)
        })
        _ = await record(await bridge.submitTokenized(
            promptTokens: prompt,
            request: request,
            requestId: "receipt-a",
            cacheScope: "scope-a",
            usageSignal: signalA))

        let signalB = EngineV2RequestUsageSignal(onCacheReady: { result in
            callbackBox.append(nonce: "nonce-b", result: result)
        })
        _ = await record(await bridge.submitTokenized(
            promptTokens: prompt,
            request: request,
            requestId: "receipt-b",
            cacheScope: "scope-b",
            usageSignal: signalB))

        #expect(engine.submitted.count == 2)
        #expect(engine.submitted[0].id == engine.submitted[1].id)
        #expect(engine.submitted[0].cacheSalt == "scope-a")
        #expect(engine.submitted[1].cacheSalt == "scope-b")
        let receiptA = try #require(engine.submitted[0].prefixCacheReceiptID)
        let receiptB = try #require(engine.submitted[1].prefixCacheReceiptID)
        #expect(receiptA != receiptB)
        #expect(receiptB.raw == receiptA.raw + 1)

        let tokenCount = 64
        let shape = [1, 1, tokenCount, 4]
        let base = MLXArray(0 ..< shape.reduce(1, *)).reshaped(shape).asType(.float16)
        let values = base + 1
        let snapshots: [(keys: MLXArray, values: MLXArray, offset: Int)?] = [
            (keys: base, values: values, offset: tokenCount)
        ]
        eval(base, values)

        // A settles only after B has registered under the same stable sampler
        // id. Its callback must still carry A's nonce, never B's.
        cache.donate(
            requestID: receiptA,
            tokens: Array(0 ..< tokenCount),
            snapshots: snapshots,
            layerKinds: layerKinds,
            cacheSalt: "scope-a")
        #expect(await callbackBox.waitForCount(1))
        #expect(callbackBox.snapshot == ["nonce-a:64"])

        // Accelerate only A's terminal-retention cleanup. It must not remove
        // B's callback before B's differently-scoped donation settles.
        cache.markReadyReceiptTerminal(
            requestID: receiptA, cleanupDelay: .milliseconds(30))
        try? await Task.sleep(for: .milliseconds(100))
        cache.donate(
            requestID: receiptB,
            tokens: Array(0 ..< tokenCount),
            snapshots: snapshots,
            layerKinds: layerKinds,
            cacheSalt: "scope-b")
        #expect(await callbackBox.waitForCount(2))
        #expect(callbackBox.snapshot == ["nonce-a:64", "nonce-b:64"])
    }

    /// Where the answer ends before its checkpoint is saved, an engine ID can
    /// outlive it: each seeded request then has its own ID and names the
    /// random stream the stable ID was, so the output is the same either way,
    /// overlapping duplicates included.
    @Test("a seeded request that ends before its save keeps its output under its own engine id")
    func seededStreamIsIndependentOfTheEngineID() async throws {
        let prompt = [11, 22, 33]
        let stable = EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: prompt)
        var outputs: [[String]] = []
        for early in [false, true] {
            let engine = StochasticScriptedEngine()
            let bridge = makeBridge(engine: engine, terminalBeforeCheckpointPublication: early)
            var streams: [AsyncStream<GenerationEvent>] = []
            for index in 0..<(early ? 2 : 1) {
                streams.append(await bridge.submitTokenized(
                    promptTokens: prompt, request: makeRequest(maxTokens: 8, seed: 42),
                    requestId: "req-own-id-\(index)"))
            }
            for stream in streams { outputs.append(chunks(await record(stream).events)) }
            let sent = engine.submitted
            #expect(sent.count == streams.count)
            #expect(sent.allSatisfy { $0.terminalPrecedesCheckpointPublication == early })
            #expect(sent.allSatisfy { $0.sampling.randomStream == (early ? stable : nil) })
            #expect(sent.map(\.id.raw) == (early ? [1, 2] : [stable]))
        }
        #expect(!outputs[0].isEmpty)
        #expect(outputs[1] == outputs[0])
        #expect(outputs[2] == outputs[0])
    }

    @Test("different seed or different prompt produce different ids (and RNG streams)")
    func seededOutputDiverges() async {
        let engine = StochasticScriptedEngine()
        let bridge = makeBridge(engine: engine)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8, seed: 42),
            requestId: "req-a"))
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8, seed: 43),
            requestId: "req-b"))
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 4], request: makeRequest(maxTokens: 8, seed: 42),
            requestId: "req-c"))
        let ids = engine.submitted.map(\.id.raw)
        #expect(Set(ids).count == 3)
    }

    @Test("unseeded submissions keep fresh monotonic ids")
    func unseededStaysMonotonic() async {
        let engine = StochasticScriptedEngine()
        let bridge = makeBridge(engine: engine)
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8),
            requestId: "req-u1"))
        _ = await record(await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8),
            requestId: "req-u2"))
        #expect(engine.submitted[0].id == CBv2RequestID(1))
        #expect(engine.submitted[1].id == CBv2RequestID(2))
    }

    @Test("a live identical seeded request falls back to a fresh id (collision guard)")
    func liveCollisionFallsBackToFreshId() async {
        // Manual engine keeps the first submission LIVE while the identical
        // second one arrives.
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let first = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8, seed: 42),
            requestId: "req-live-a")
        let second = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(maxTokens: 8, seed: 42),
            requestId: "req-live-b")
        #expect(engine.submitted.count == 2)
        let firstId = engine.submitted[0].id
        let secondId = engine.submitted[1].id
        // First got the stable seeded id; the overlapping duplicate got a
        // fresh monotonic id (documented reproducibility waiver) — never a
        // duplicate live id inside the engine.
        #expect(firstId.raw & EngineV2Bridge.seededIdTagBit != 0)
        #expect(secondId.raw & EngineV2Bridge.seededIdTagBit == 0)
        #expect(firstId != secondId)
        withExtendedLifetime((first, second)) {}
    }

    @Test("stableSeededRawId is deterministic, tagged, and input-sensitive")
    func stableSeededRawIdProperties() {
        let a = EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: [1, 2, 3])
        let b = EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: [1, 2, 3])
        #expect(a == b)
        #expect(a & EngineV2Bridge.seededIdTagBit != 0)
        #expect(a != EngineV2Bridge.stableSeededRawId(seed: 43, promptTokens: [1, 2, 3]))
        #expect(a != EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: [1, 2]))
        #expect(a != EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: [1, 2, 4]))
        // Empty prompt still derives a valid tagged id.
        let empty = EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: [])
        #expect(empty & EngineV2Bridge.seededIdTagBit != 0)
    }
}

// Bounded metadata holdback lives in MLXLMServer's canonical encoder
// (EventBoundLogprobsTests). The relay channel cap that the GLM and Nemotron
// paths still use is covered by EngineV2LogprobsChannelCapTests.

// MARK: - Paged KV backend: capacity mapping, heartbeat bind, shared-gate skip

@Suite("EngineV2Bridge paged KV backend")
struct EngineV2BridgePagedKVTests {

    @Test("terminal kv_capacity_exhausted maps to the retryable capacity error")
    func terminalCapacityErrorMapsToTokenBudget() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .error(
                    CBv2KVError.capacityExhaustedFinishPrefix
                        + "capacityExhausted(needed: 9, available: 1)"),
                usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
        ]))
        let bridge = makeBridge(engine: engine, kvBackendKind: .paged)
        let (events, _) = await record(await bridge.submit(
            request: makeRequest(), requestId: "req-cap-1"))
        guard case .error(let message)? = events.last else {
            Issue.record("expected terminal error, got \(events)")
            return
        }
        // The canonical capacity prefix is what the scheduler-error
        // classifier (and the coordinator) string-match for retryable
        // 429-class handling — never an in-band 5xx.
        #expect(message.hasPrefix("token_budget_exhausted:"), "got: \(message)")
    }

    @Test("other terminal engine errors pass through unmapped")
    func terminalNonCapacityErrorPassesThrough() async {
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .error("engine exploded"),
                usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
        ]))
        let bridge = makeBridge(engine: engine)
        let (events, _) = await record(await bridge.submit(
            request: makeRequest(), requestId: "req-cap-2"))
        guard case .error(let message)? = events.last else {
            Issue.record("expected terminal error, got \(events)")
            return
        }
        #expect(message == "engine exploded")
    }

    @Test("heartbeat binds advertised capacity to backend pool truth")
    func heartbeatBindsToBackendCapacity() async {
        // Ledger grew past the construction-fixed pool (paged re-slice
        // GROW): the advertised token budget must bind to pool truth.
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 100_000, kvBytesBackendCapacity: 60_000,
                activeTokens: 0))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 1_000)
        #expect(await bridge.backendSlotCapacity().activeTokenBudgetMax == 60)
        // The fleet-residency clamp still binds from below when tighter.
        #expect(
            await bridge.backendSlotCapacity(kvBytesBudgetClamp: 40_000)
                .activeTokenBudgetMax == 40)
    }

    @Test("fixed-reference reslice never claims physical reclaim or grows past the pool")
    func pagedResliceKeepsPhysicalTruth() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 60_000, kvBytesBackendCapacity: 60_000,
                activeTokens: 0))
        let bridge = makeBridge(
            engine: engine,
            kvBytesPerToken: 1_000,
            kvBackendKind: .paged)

        await bridge.updateKVBytesCapacity(20_000)
        #expect(engine.capacity().kvBytesCapacity == 20_000)
        #expect(engine.capacity().kvBytesBackendCapacity == 60_000)
        #expect(await bridge.kvBackendPoolBytes() == 60_000)
        #expect(await bridge.slotKVBytesClaim() == 60_000)
        #expect(await bridge.resliceAdmissionBytesClaim() == 20_000)

        // Growing the logical target cannot mint physical pages.
        await bridge.updateKVBytesCapacity(100_000)
        #expect(engine.capacity().kvBytesCapacity == 60_000)
        #expect(engine.capacity().kvBytesBackendCapacity == 60_000)
        #expect(await bridge.backendSlotCapacity().activeTokenBudgetMax == 60)
    }

    @Test("segmented reslice follows shrink and regrow while retaining live ownership")
    func segmentedResliceFollowsAdmittedGrant() async throws {
        let storage = PagedKVStorageSnapshot(
            generation: UUID(), captureSequence: 1, capturedUptimeNanoseconds: 1,
            grantBytes: 60_000, committedBytes: 40_000, reservedPageBytes: 32_000,
            livePageBytes: 32_000, poisonBytes: 4_000, slackBytes: 4_000,
            segmentCount: 1, addressPages: 16, nominalKVBytes: 32_000,
            physicalFloorOverheadBytes: 8_000, allocationFailures: 0,
            admissionRefusals: 0, grantRefusals: 0, grantEpochRetries: 0)
        let engine = ScriptedCBv2Engine(script: .manual, capacity: .init(
            activeRequests: 1, waitingRequests: 0, kvBytesInUse: 32_000,
            kvBytesCapacity: 60_000, kvBytesBackendCapacity: 60_000,
            kvBytesReserved: 40_000, activeTokens: 32, pagedStorage: storage))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 1_000, kvBackendKind: .paged)
        await bridge.updateKVBytesCapacity(20_000)
        #expect(engine.capacity().kvBytesCapacity == 20_000)
        #expect(engine.capacity().pagedStorage?.committedBytes == 40_000)
        #expect(engine.capacity().pagedStorage?.overGrantBytes == 20_000)
        #expect(await bridge.pagedPoolResizeShortfall() == nil)
        await bridge.updateKVBytesCapacity(100_000)
        #expect(engine.capacity().kvBytesCapacity == 100_000)
        #expect(engine.capacity().pagedStorage?.committedBytes == 40_000)
        #expect(await bridge.kvBackendPoolBytes() == 100_000)
        #expect(await bridge.backendSlotCapacity().activeTokenBudgetMax == 100)
        #expect(await bridge.pagedPoolResizeShortfall() == nil)
    }

    @Test("unknown backend capacity (0) does not bind")
    func heartbeatUnknownBackendCapacityNoBind() async {
        let engine = ScriptedCBv2Engine(
            script: .manual,
            capacity: CBv2CapacitySnapshot(
                activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
                kvBytesCapacity: 100_000, activeTokens: 0))
        let bridge = makeBridge(engine: engine, kvBytesPerToken: 1_000)
        #expect(await bridge.backendSlotCapacity().activeTokenBudgetMax == 100)
    }

    @Test("paged slots skip the per-request shared-KV reserve")
    func pagedSlotSkipsSharedKVReserve() async {
        // A reservation this large fails on ANY real machine (1 GiB per
        // token × thousands of tokens), so a CONTIGUOUS bridge rejects at
        // the shared gate before the engine ever sees the submit…
        let hugeRate = 1 << 30
        let budget = GlobalKVCacheBudget()
        let contiguousEngine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
        ]))
        let contiguousBridge = makeBridge(
            engine: contiguousEngine, kvBytesPerToken: hugeRate, kvBudget: budget,
            kvBackendKind: .contiguous)
        let (contiguousEvents, _) = await record(await contiguousBridge.submit(
            request: makeRequest(), requestId: "req-gate-1"))
        guard case .error(let rejected)? = contiguousEvents.last else {
            Issue.record("expected shared-gate rejection, got \(contiguousEvents)")
            return
        }
        #expect(rejected.hasPrefix("token_budget_exhausted:"))
        #expect(contiguousEngine.submitted.isEmpty)

        // …while a PAGED bridge admits: its pool is construction-committed
        // and already counted once in MLX residency — a per-request
        // reservation on top would double-count and collapse the gate.
        let pagedEngine = ScriptedCBv2Engine(script: .stream([
            .finished(
                reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 0))
        ]))
        let pagedBridge = makeBridge(
            engine: pagedEngine, kvBytesPerToken: hugeRate, kvBudget: budget,
            kvBackendKind: .paged)
        _ = await record(await pagedBridge.submit(
            request: makeRequest(), requestId: "req-gate-2"))
        #expect(pagedEngine.submitted.count == 1)
    }
}

// MARK: - Loop guard

@Suite("EngineV2 loop guard: a repeating row ends as length")
struct EngineV2LoopGuardBridgeTests {
    private struct Ending {
        var chunks = 0
        var infos: [(prompt: Int, completion: Int, reason: String?)] = []
        var errors: [String] = []
    }

    private func drain(_ stream: AsyncStream<GenerationEvent>) async -> Ending {
        var ending = Ending()
        for await event in stream {
            switch event {
            case .chunk: ending.chunks += 1
            case .info(let prompt, let completion, _, let reason):
                ending.infos.append((prompt, completion, reason))
            case .error(let message): ending.errors.append(message)
            case .terminal(let cause, _, _, _): ending.errors.append(cause.rawValue)
            case .logprobs: break
            }
        }
        return ending
    }

    private func loopGuard() -> GenerationLoopGuard {
        GenerationLoopGuard(modelType: "gemma4", toolCallMarkers: GenerationLoopGuardPolicy.genericToolCallMarkers)
    }

    /// A retained native fault in the installation's media preparation fences
    /// its bridge: the running row is cancelled in the engine, and a later
    /// submission is refused before the engine sees it.
    @Test("a retained-fault fence cancels every row and refuses every later submission")
    func retainedFaultFenceStopsRowsAndRefusesSubmissions() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let first = await bridge.submitTokenized(
            promptTokens: [1, 2, 3], request: makeRequest(), requestId: "req-running")
        let engineId = try #require(await bridge._testEngineRequestId(for: "req-running"))
        await bridge.fenceAfterRetainedFault()
        #expect(engine.cancelled == [engineId])
        engine.manualContinuation?.yield(
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 3, completionTokens: 0)))
        engine.manualContinuation?.finish()
        _ = await drain(first)
        let later = await drain(await bridge.submitTokenized(
            promptTokens: [4, 5, 6], request: makeRequest(), requestId: "req-later"))
        #expect(engine.submitted.count == 1)
        #expect(later.chunks == 0)
        #expect(later.errors == ["request queue full: engine is shutting down"])
    }

    /// The installation's owner closes the fence as it publishes a retained
    /// fault, before the bridge's cancellation sweep: a submission already
    /// inside the bridge, paused before its commit, is refused at the commit.
    @Test("a closed retained-fault fence refuses a submission paused before its commit")
    func closedRetainedFaultFenceRefusesAPausedSubmission() async throws {
        // A finite script: an admission past the fence ends instead of hanging.
        let engine = ScriptedCBv2Engine(script: .stream([
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 3, completionTokens: 0)),
        ]))
        let bridge = makeBridge(engine: engine)
        let gate = SuperHTTPTerminalGate()
        await bridge._testInstallPreSubmitGate { await gate.hold() }
        let submission = Task {
            await bridge.submitTokenized(promptTokens: [1, 2, 3], request: makeRequest(), requestId: "req-paused")
        }
        try await superHTTPEventually("the submission is paused before its commit") { await gate.entered }
        bridge.retainedFaultFence.close()
        await gate.release()
        let refused = await drain(await submission.value)
        #expect(engine.submitted.isEmpty)
        #expect(refused.chunks == 0)
        #expect(refused.errors == ["request queue full: engine is shutting down"])
    }

    /// Window 7's Gemma q63: one 19-token clause, verbatim, until the cap.
    private func yieldLoop(_ engine: ScriptedCBv2Engine, count: Int, firstText: String = "w") {
        let block = Array(900..<919)
        for index in 0..<count {
            engine.manualContinuation?.yield(.delta(
                text: index == 0 ? firstText : "w", tokens: [block[index % block.count]], logprobs: nil))
        }
    }

    @Test("the row is stopped in the engine and ends as length with the tokens produced, no error")
    func repeatingRowEndsAsLength() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let sink = TelemetrySink()
        let bridge = makeBridge(engine: engine, telemetry: sink)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(), requestId: "req-loop",
            loopGuard: loopGuard())
        let engineId = try #require(await bridge._testEngineRequestId(for: "req-loop"))
        yieldLoop(engine, count: 4_200)
        // The engine's answer to the guard's cancel, after the in-flight steps.
        engine.manualContinuation?.yield(
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 5, completionTokens: 4_200)))
        engine.manualContinuation?.finish()
        let ending = await drain(stream)
        #expect(engine.cancelled == [engineId])
        #expect(ending.errors.isEmpty)
        #expect(ending.chunks == 4_200)
        #expect(ending.infos.count == 1)
        #expect(ending.infos.first?.prompt == 5)
        #expect(ending.infos.first?.completion == 4_200)
        #expect(ending.infos.first?.reason == "length")
        let stops = sink.events.filter { $0.fields?["operation"]?.description == "engine_v2_loop_guard" }
        #expect(stops.count == 1)
        #expect(stops.first?.fields?["period_tokens"]?.description == "19")
        #expect(stops.first?.fields?["generated_tokens"]?.description == "4096")
        #expect(stops.first?.fields?["model"]?.description == "gemma-4-27b-it")
        #expect(stops.first?.requestId == "req-loop")
    }

    @Test("a long answer that does not repeat runs to its own end")
    func varyingRowIsNotStopped() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(), requestId: "req-long",
            loopGuard: loopGuard())
        var state: UInt64 = 29
        for _ in 0..<8_000 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            engine.manualContinuation?.yield(
                .delta(text: "v", tokens: [Int(state >> 40) % 50_000 + 1_000], logprobs: nil))
        }
        engine.manualContinuation?.yield(
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 8_000)))
        engine.manualContinuation?.finish()
        let ending = await drain(stream)
        #expect(engine.cancelled.isEmpty)
        #expect(ending.errors.isEmpty)
        #expect(ending.infos.first?.reason == "stop")
    }

    @Test("a repeating tool call is never cut")
    func toolCallIsNotStopped() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(), requestId: "req-tool",
            loopGuard: loopGuard())
        yieldLoop(engine, count: 6_000, firstText: "<tool_call>")
        engine.manualContinuation?.yield(
            .finished(reason: .length, usage: CBv2Usage(promptTokens: 5, completionTokens: 6_000)))
        engine.manualContinuation?.finish()
        let ending = await drain(stream)
        #expect(engine.cancelled.isEmpty)
        #expect(ending.infos.first?.reason == "length")
    }

    @Test("without a guard the same loop runs on, and a caller's cancel still ends as cancelled")
    func unguardedAndCallerCancel() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(), requestId: "req-plain")
        let engineId = try #require(await bridge._testEngineRequestId(for: "req-plain"))
        yieldLoop(engine, count: 6_000)
        // Only the caller's cancel reaches the engine.
        await bridge.cancel(requestId: "req-plain")
        engine.manualContinuation?.yield(
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 5, completionTokens: 6_000)))
        engine.manualContinuation?.finish()
        let ending = await drain(stream)
        #expect(engine.cancelled == [engineId])
        #expect(ending.errors == ["request cancelled"])
        #expect(ending.infos.first?.reason == nil)
    }

    @Test("a caller's cancel of a guarded row that never repeated still ends as cancelled")
    func callerCancelOfAGuardedRow() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(), requestId: "req-guarded-cancel",
            loopGuard: loopGuard())
        let engineId = try #require(await bridge._testEngineRequestId(for: "req-guarded-cancel"))
        yieldLoop(engine, count: 200)
        await bridge.cancel(requestId: "req-guarded-cancel")
        engine.manualContinuation?.yield(
            .finished(reason: .cancelled, usage: CBv2Usage(promptTokens: 5, completionTokens: 200)))
        engine.manualContinuation?.finish()
        let ending = await drain(stream)
        #expect(engine.cancelled == [engineId])
        #expect(ending.errors == ["request cancelled"])
        #expect(ending.infos.first?.reason == nil)
    }

    @Test("an engine failure after the guard fired keeps its error")
    func failureAfterTheStopKeepsItsError() async throws {
        let engine = ScriptedCBv2Engine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let stream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3, 4, 5], request: makeRequest(), requestId: "req-loop-fault",
            loopGuard: loopGuard())
        yieldLoop(engine, count: 4_200)
        engine.manualContinuation?.yield(
            .finished(reason: .error("engine fault"), usage: CBv2Usage(promptTokens: 5, completionTokens: 4_200)))
        engine.manualContinuation?.finish()
        let ending = await drain(stream)
        #expect(engine.cancelled.count == 1)
        #expect(ending.infos.isEmpty)
        #expect(ending.errors == ["engine fault"])
    }
}
