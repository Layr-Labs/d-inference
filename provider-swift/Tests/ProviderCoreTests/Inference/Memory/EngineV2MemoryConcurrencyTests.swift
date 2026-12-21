import Foundation
import MLX
import Testing
@testable import MLXLMCommon
@testable import ProviderCore

@Suite("Ordinary EngineV2 fixed-workspace concurrency", .serialized)
struct EngineV2MemoryConcurrencyTests {
    private let gib = 1 << 30
    // Qwen-like reservation geometry only; the fixture never allocates this workspace.
    private let workspace = 619_000_000
    private let rate = 8

    private func fixture(
        grant: Int, configured: Int = 4, fixedBytes: Int = 619_000_000,
        watermark: Double = 0.05, auxiliaryBytes: Int = 0,
        auxiliaryGranularity: Int = 1,
        model: MemoryConcurrencyModel = MemoryConcurrencyModel(),
        backend: (any CBv2KVBackend)? = nil,
        budget: GlobalKVCacheBudget? = nil
    ) -> (engine: EngineV2, bridge: EngineV2Bridge) {
        let engine = EngineV2(
            model: model, layerKinds: model.kinds,
            backend: backend ?? CBv2ContiguousKVBackend(config: .init(bytesCapacity: grant)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: model.kinds),
            sampler: CBv2GreedySampler(),
            schedulerConfig: .init(
                maxConcurrentRequests: max(1, configured), maxBatchedTokensPerStep: 8,
                prefillChunkSize: 8, maxWaiting: 8, enablePrefixCache: false),
            admissionConfig: .init(watermarkFraction: watermark,
                elementBytes: 4, fixedBytesPerRequest: fixedBytes))
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "ordinary-fixed-workspace",
            tokenizer: TokenizerHandle(StubBridgeTokenizer()), eosTokenIds: [],
            maxConcurrentRequests: configured, kvBytesPerToken: rate + auxiliaryBytes,
            fixedRequestBytes: engine.resolvedFixedBytesPerRequest,
            auxiliaryBytesPerToken: auxiliaryBytes,
            auxiliaryTokenGranularity: auxiliaryGranularity, kvBudget: budget)
        return (engine, bridge)
    }

    @Test("2 GiB serves one ordinary request instead of reserving four or eight workspaces")
    func ordinaryIdleSlotRetainsUsableKV() async {
        for configured in [4, 8] {
            let (engine, bridge) = fixture(grant: 2 * gib, configured: configured)
            #expect(engine.nativeShutdownExecutionContractID == nil)
            #expect(!bridge.tracksNativeShutdown)
            #expect(engine.resolvedFixedBytesPerRequest == workspace)
            #expect(configured * workspace > engine.capacity().kvBytesCapacity)

            let slot = await bridge.backendSlotCapacity()
            #expect(slot.state == "idle")
            #expect(slot.maxConcurrency == 1)
            #expect(await bridge.effectiveServingConcurrency(allowExpansion: true) == 1)
            #expect(slot.activeTokenBudgetMax == Int64(
                (engine.admissibleKVBytesCapacity - workspace) / rate))
            #expect(slot.activeTokenBudgetMax * Int64(rate) >= Int64(gib))
            #expect(slot.activeTokenBudgetUsed == 0)
            let stream = await bridge.submitTokenized(promptTokens: [1, 1],
                request: .init(model: "ordinary-fixed-workspace", messages: [], max_tokens: 1),
                requestId: "first-at-reduced-width", cacheEnabled: false)
            #expect(await errors(in: stream).isEmpty)
            #expect(await bridge._testCounters().admits == 1)
            #expect(await bridge._testCounters().firstTokens == 1)
            #expect(await bridge.activeRequestCount() == 0)
            #expect(await bridge.backendSlotCapacity().activeTokenBudgetUsed == 0)
            await bridge.shutdown()
        }
    }

    @Test("grant shrink, exact minimum-KV boundary, and recovery use the same live ceiling")
    func liveGrantCycleAndMinimumBoundary() async {
        let (engine, bridge) = fixture(grant: 8 * gib, configured: 8, watermark: 0)
        for (grant, expected) in [
            (8 * gib, 8), (2 * gib, 1), (gib + workspace - 1, 0),
            (gib + workspace, 1), (gib, 0), (0, 0), (-1, 0), (8 * gib, 8),
        ] {
            await bridge.updateKVBytesCapacity(grant)
            let slot = await bridge.backendSlotCapacity()
            #expect(engine.capacity().kvBytesCapacity == max(0, grant))
            #expect(engine.capacity().kvBytesBackendCapacity == max(0, grant))
            #expect(slot.maxConcurrency == UInt32(expected))
            #expect(await bridge.effectiveServingConcurrency(allowExpansion: true) == expected)
            let allowed = await bridge.acquireServiceAllowance(requestID: "probe")
            #expect(allowed == (expected > 0))
            await bridge.releaseServiceAllowance(requestID: "probe")
            if expected > 0 {
                #expect(slot.activeTokenBudgetMax == Int64((grant - expected * workspace) / rate))
                #expect(slot.activeTokenBudgetMax * Int64(rate) >= Int64(gib))
            } else {
                #expect(slot.activeTokenBudgetMax == 0)
            }
        }
        await bridge.shutdown()
    }

    @Test("ordinary concurrency honors the real watermark, fixed backend, and live fleet clamp")
    func admissionAndBackendCeilingsRemainAuthoritative() async {
        let (engine, bridge) = fixture(grant: 4 * gib, watermark: 0.25)
        #expect(engine.admissibleKVBytesCapacity == 3 * gib)
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.maxConcurrency == 3)
        #expect(slot.activeTokenBudgetMax == Int64((3 * gib - 3 * workspace) / rate))
        let clamped = await bridge.backendSlotCapacity(kvBytesBudgetClamp: 2 * gib)
        #expect(clamped.maxConcurrency == 1)
        #expect(clamped.activeTokenBudgetMax == Int64((2 * gib - workspace) / rate))
        let raised = await bridge.backendSlotCapacity(kvBytesBudgetClamp: 8 * gib)
        #expect(raised.maxConcurrency == slot.maxConcurrency)
        #expect(raised.activeTokenBudgetMax == slot.activeTokenBudgetMax)
        #expect(await bridge.backendSlotCapacity(kvBytesBudgetClamp: -1).activeTokenBudgetMax == 0)
        await bridge.shutdown()

        // A real EngineV2 ledger may grow while its backend cannot. No pool bytes
        // or model weights are allocated by this capacity-only backend fixture.
        let (fixedEngine, fixedBridge) = fixture(grant: 2 * gib,
            backend: MemoryConcurrencyFixedBackend(bytesCapacity: 2 * gib))
        await fixedBridge.updateKVBytesCapacity(8 * gib)
        #expect(fixedEngine.capacity().kvBytesCapacity == 8 * gib)
        #expect(fixedEngine.capacity().kvBytesBackendCapacity == 2 * gib)
        let fixed = await fixedBridge.backendSlotCapacity()
        #expect(fixed.maxConcurrency == 1)
        #expect(await fixedBridge.effectiveServingConcurrency(allowExpansion: true) == 1)
        #expect(fixed.activeTokenBudgetMax == Int64((2 * gib - workspace) / rate))
        await fixedBridge.shutdown()
    }

    @Test("shrinking below accepted work keeps every commitment and refuses new work until recovery")
    func activeCommitmentsSurviveGrantShrink() async {
        let model = MemoryConcurrencyModel(holdFirstForward: true)
        defer { model.release() }
        let budget = GlobalKVCacheBudget(memorySnapshot: {
            .init(total: 64 << 30, active: 0, cache: 0, systemAvailable: 64 << 30)
        })
        let (engine, bridge) = fixture(grant: 4 * gib, model: model, budget: budget)
        let request = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 1)
        let first = await bridge.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "active-first", cacheEnabled: false)
        let deadline = ContinuousClock.now + .seconds(10)
        while !model.forwardEntered, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(model.forwardEntered)
        let second = await bridge.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "active-second", cacheEnabled: false)
        #expect(await bridge.activeRequestCount() == 2)
        let committed = 2 * (workspace + 3 * rate)
        #expect(await budget.outstandingReservedBytes() == UInt64(committed))
        let reserved = engine.admissionForTesting.bytesReserved
        #expect(reserved >= workspace)

        for (grant, expected) in [(2 * gib, 1), (0, 0)] {
            await bridge.updateKVBytesCapacity(grant)
            let slot = await bridge.backendSlotCapacity()
            #expect(slot.maxConcurrency == UInt32(expected))
            #expect(slot.maxTokensPotential == 6)
            #expect(slot.activeTokenBudgetUsed == Int64(committed / rate))
            #expect(await budget.outstandingReservedBytes() == UInt64(committed))
            #expect(engine.admissionForTesting.bytesReserved == reserved)
            let allowed = await bridge.acquireServiceAllowance(requestID: "after-shrink")
            #expect(!allowed)
            await bridge.releaseServiceAllowance(requestID: "after-shrink")
            #expect(await bridge.activeRequestCount() == 2)
        }

        await bridge.updateKVBytesCapacity(4 * gib)
        let recovered = await bridge.backendSlotCapacity()
        #expect(recovered.maxConcurrency == 4)
        #expect(recovered.activeTokenBudgetUsed == Int64(committed / rate))
        #expect(recovered.activeTokenBudgetMax == Int64(
            (engine.admissibleKVBytesCapacity - 2 * workspace) / rate))
        #expect(await bridge.acquireServiceAllowance(requestID: "after-growth"))
        await bridge.releaseServiceAllowance(requestID: "after-growth")
        model.release()
        #expect(await errors(in: first).isEmpty)
        #expect(await errors(in: second).isEmpty)
        await bridge.shutdown()
        #expect(await budget.outstandingReservedBytes() == 0)
        #expect(budget.serviceBudget.count == 0)
        #expect(engine.admissionForTesting.bytesReserved == 0)
    }

    @Test("pending submissions consume the reduced width across actor suspension and cancellation")
    func suspendedSubmissionCannotOverbookWorkspace() async {
        let (_, bridge) = fixture(grant: 2 * gib)
        let gate = UpgradeBarrier()
        await bridge._testInstallPreSubmitGate { await gate.wait() }
        // Zero-output work completes without a forward once the gate is released.
        let request = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 0)
        let pending = Task {
            await bridge.submitTokenized(promptTokens: [1], request: request,
                requestId: "pending", cacheEnabled: false)
        }
        await gate.observeEntry()
        #expect(await bridge._testPendingSubmissionCount() == 1)
        let refused = await bridge.submitTokenized(promptTokens: [1], request: request,
            requestId: "overbooked", cacheEnabled: false)
        #expect(await errors(in: refused) == [
            "token_budget_exhausted: whole-Mac service allowance exhausted",
        ])

        await bridge.updateKVBytesCapacity(4 * gib)
        let admitted = await bridge.submitTokenized(promptTokens: [1], request: request,
            requestId: "after-growth", cacheEnabled: false)
        #expect(await errors(in: admitted).isEmpty)
        // Terminal delivery can precede the second pump releasing its identity.
        // The first submission remains blocked at the gate throughout retirement.
        let deadline = ContinuousClock.now + .seconds(5)
        while await bridge._testPendingSubmissionCount() > 1, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(await bridge._testPendingSubmissionCount() == 1)
        await bridge.updateKVBytesCapacity(2 * gib)
        #expect(await !bridge.acquireServiceAllowance(requestID: "still-pending"))
        await bridge.releaseServiceAllowance(requestID: "still-pending")
        await bridge.cancel(requestId: "pending")
        await gate.release()
        _ = await errors(in: pending.value)
        #expect(await bridge.awaitRequestsReleased())
        #expect(await bridge._testPendingSubmissionCount() == 0)
        #expect(await bridge.acquireServiceAllowance(requestID: "after-cancel"))
        await bridge.releaseServiceAllowance(requestID: "after-cancel")
        #expect(await bridge.backendSlotCapacity().activeTokenBudgetUsed == 0)
        await bridge.shutdown()
    }

    @Test("unrepresentable overhead and disabled concurrency fail closed without integer traps")
    func overflowAndZeroConcurrency() async {
        for auxiliaryBytes in [0, 1] {
            let (_, bridge) = fixture(grant: 8 * gib, fixedBytes: Int.max,
                auxiliaryBytes: auxiliaryBytes, auxiliaryGranularity: 2)
            if auxiliaryBytes > 0 {
                #expect(await bridge.maximumRequestOverheadBytes() == nil)
            }
            #expect(await bridge.effectiveServingConcurrency(allowExpansion: true) == 0)
            let slot = await bridge.backendSlotCapacity()
            #expect(slot.maxConcurrency == 0)
            #expect(slot.activeTokenBudgetMax == 0)
            #expect(await !bridge.acquireServiceAllowance(requestID: "overflow"))
            await bridge.releaseServiceAllowance(requestID: "overflow")
            await bridge.shutdown()
        }
        let (_, bridge) = fixture(grant: 8 * gib, configured: 0)
        #expect(await bridge.effectiveServingConcurrency(allowExpansion: true) == 0)
        #expect(await bridge.backendSlotCapacity().maxConcurrency == 0)
        #expect(await !bridge.acquireServiceAllowance(requestID: "disabled"))
        await bridge.releaseServiceAllowance(requestID: "disabled")
        await bridge.shutdown()
    }

    @Test("zero-overhead ordinary engines keep their width at or above 1 GiB and advertise width 0 below it")
    func statelessOrdinaryBehaviorIsUnchanged() async {
        let (_, bridge) = fixture(grant: 8 * gib, configured: 8, fixedBytes: 0)
        for grant in [8 * gib, 2 * gib, gib - 1, 1, 0] {
            await bridge.updateKVBytesCapacity(grant)
            let belowFloor = grant < gib
            #expect(await bridge.maximumRequestOverheadBytes() == 0)
            #expect(await bridge.effectiveServingConcurrency(allowExpansion: true) == 8)
            let slot = await bridge.backendSlotCapacity()
            #expect(slot.maxConcurrency == (belowFloor ? 0 : 8))
            #expect(slot.activeTokenBudgetMax == (belowFloor ? 0 : Int64(grant / rate)))
            #expect(await bridge.acquireServiceAllowance(requestID: "stateless") == !belowFloor)
            await bridge.releaseServiceAllowance(requestID: "stateless")
        }
        await bridge.shutdown()
    }

    @Test("G: a zero-overhead request below 1 GiB is refused before any token, with the allowance marker")
    func subFloorRequestIsRefusedBeforeAnyToken() async throws {
        let (_, bridge) = fixture(grant: 8 * gib, configured: 8, fixedBytes: 0)
        let request = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 1)
        await bridge.updateKVBytesCapacity(gib - 1)
        #expect(await bridge.lastRequestedKVBytesCapacity == gib - 1, "G: the grant is set by a real resize")
        let below = try #require(await Self.drain(bridge.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "g-below", cacheEnabled: false), within: .seconds(10)), "G: the request ends within 10 s")
        #expect(!below.contains(where: Self.isToken), "G: no token before the refusal")
        #expect(Self.errors(below) == [EngineV2Bridge.serviceAllowanceExhausted],
            "G: exactly the allowance's retryable marker")
        #expect(await bridge.subFloorRefusalCountForTesting == 1, "G: the sub-floor refusal counter ticks")

        await bridge.updateKVBytesCapacity(gib)
        let control = try #require(await Self.drain(bridge.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "g-control", cacheEnabled: false), within: .seconds(10)), "G control: the request ends within 10 s")
        #expect(control.contains(where: Self.isToken), "G control: at exactly 1 GiB the request is served")
        await bridge.shutdown()
    }

    @Test("R2' pin: a zero-overhead bridge resized to exactly 1 GiB keeps its width, grants, and serves")
    func zeroOverheadExactlyAtTheFloorServes() async throws {
        let (_, bridge) = fixture(grant: 8 * gib, configured: 8, fixedBytes: 0)
        await bridge.updateKVBytesCapacity(gib)
        #expect(await bridge.lastRequestedKVBytesCapacity == gib, "R2': the grant is set to exactly 1 GiB")
        #expect(await bridge.grantBelowMinimumKV() == false, "R2': exactly 1 GiB is not below the floor")
        #expect(await bridge.backendSlotCapacity().maxConcurrency == 8, "R2': width n at exactly 1 GiB")
        let granted = await bridge.acquireServiceAllowance(requestID: "r2-at-floor")
        await bridge.releaseServiceAllowance(requestID: "r2-at-floor")
        #expect(granted, "R2': the allowance grants at exactly 1 GiB")
        let request = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 1)
        let events = try #require(await Self.drain(bridge.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "r2-first-token", cacheEnabled: false), within: .seconds(10)), "R2': the request ends within 10 s")
        #expect(events.contains(where: Self.isToken), "R2': a first token arrives at exactly 1 GiB")
        await bridge.shutdown()
    }

    @Test("pin: a bridge never resized is never refused, even when built below 1 GiB")
    func unsetGrantNeverRefuses() async throws {
        let (_, bridge) = fixture(grant: 512 << 20, configured: 8, fixedBytes: 0)
        #expect(await bridge.lastRequestedKVBytesCapacity == nil, "unset: the grant was never set")
        #expect(await bridge.grantBelowMinimumKV() == false, "unset: an unset grant never counts")
        #expect(await bridge.backendSlotCapacity().maxConcurrency == 8, "unset: the advertised width is unchanged")
        let request = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 1)
        let events = try #require(await Self.drain(bridge.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "unset-grant", cacheEnabled: false), within: .seconds(10)), "unset: the request ends within 10 s")
        #expect(events.contains(where: Self.isToken), "unset: the request is served")
        #expect(await bridge.subFloorRefusalCountForTesting == 0, "unset: no sub-floor refusal")
        await bridge.shutdown()
    }

    @Test("T-b (i) pin: a lone row shrunk below its live use, whose first re-prefill chunk fits, ends with the exhaustion marker after its tokens")
    func shrunkRowEndsWithTheExhaustionMarker() async throws {
        let model = PausableModel()
        defer { model.resume() }
        let (engine, bridge) = textFixture(model: model, grant: 8 * gib, configured: 1)
        // 40 prompt tokens prefill in five 8-token chunks; the hold lands on the first decode step.
        model.pauseAtDecode(rows: 1)
        let request = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 64)
        let tally = StreamTally(await bridge.submitTokenized(promptTokens: Array(repeating: 1, count: 40),
            request: request, requestId: "tb-exhaust", cacheEnabled: false))
        try #require(await model.waitUntilPaused(within: .seconds(10)), "the row is held at its first decode step")
        let admission = engine.admissionForTesting
        // 20 tokens' bytes: the first 8-token re-prefill chunk fits the ledger, but the
        // contiguous backend's estimate for the re-admitted row (its tokens + 256 slots) doesn't.
        let ceiling = admission.allocatedBytes(forTokens: 20)
        try #require(admission.allocatedBytes(forTokens: 8) <= ceiling, "the first re-prefill chunk fits the shrunk ledger")
        try #require(admission.bytesReserved > ceiling, "the row's live use exceeds the shrunk ledger")
        await bridge.updateKVBytesCapacity(ceiling)
        #expect(await bridge.lastRequestedKVBytesCapacity == ceiling, "T-b (i): the grant is set by a real resize")
        model.resume()
        let events = try #require(await tally.finished(within: .seconds(30)), "T-b (i): the stream ends within 30 s")
        let errors = Self.errors(events)
        #expect(events.contains(where: Self.isToken), "T-b (i): tokens were streamed before the end")
        #expect(errors.count == 1 && errors[0].hasPrefix("token_budget_exhausted: KV capacity exhausted after requeues"),
            "T-b (i): exactly one retryable exhaustion marker")
        #expect(engine.preemptionCount >= 1, "T-b (i): the row was preempted")
        await bridge.shutdown()
    }

    @Test("N1-MIN pin: two rows on a survivor shrunk below their live use both complete, the younger after a preemption")
    func shrunkRowsBothComplete() async throws {
        let model = PausableModel()
        defer { model.resume() }
        let (engine, bridge) = textFixture(model: model, grant: 8 * gib, configured: 2)
        // The hold lands on the first decode step over both rows: the older (600 prompt
        // tokens, 32 to go) has just finished its prefill, the younger (40 prompt
        // tokens, 200 to go) is still decoding.
        model.pauseAtDecode(rows: 2)
        let older = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 32)
        let younger = ChatCompletionRequest(model: "ordinary-fixed-workspace", messages: [], max_tokens: 200)
        let first = StreamTally(await bridge.submitTokenized(promptTokens: Array(repeating: 1, count: 600),
            request: older, requestId: "n1-older", cacheEnabled: false))
        let second = StreamTally(await bridge.submitTokenized(promptTokens: Array(repeating: 1, count: 40),
            request: younger, requestId: "n1-younger", cacheEnabled: false))
        try #require(await model.waitUntilPaused(within: .seconds(20)), "both rows are held at a shared decode step")
        let admission = engine.admissionForTesting
        // The older row's whole sequence fits; the two rows' live use doesn't.
        let ceiling = admission.allocatedBytes(forTokens: 600 + 32)
        try #require(admission.bytesReserved > ceiling, "the two rows' live use exceeds the shrunk ledger")
        await bridge.updateKVBytesCapacity(ceiling)
        #expect(await bridge.lastRequestedKVBytesCapacity == ceiling, "N1-MIN: the grant is set by a real resize")
        model.resume()
        let olderEvents = try #require(await first.finished(within: .seconds(30)), "N1-MIN: the older row ends within 30 s")
        let youngerEvents = try #require(await second.finished(within: .seconds(30)), "N1-MIN: the younger row ends within 30 s")
        #expect(Self.errors(olderEvents).isEmpty && Self.finishReason(olderEvents) == "length",
            "N1-MIN: the older row completes")
        #expect(Self.errors(youngerEvents).isEmpty && Self.finishReason(youngerEvents) == "length",
            "N1-MIN: the younger row completes after its preemption")
        #expect(engine.preemptionCount >= 1, "N1-MIN: a row was preempted")
        await bridge.shutdown()
    }

    /// A real ordinary zero-overhead engine (no watermark) whose detokenizer
    /// emits text, so streamed tokens reach the client as chunks.
    private func textFixture(model: PausableModel, grant: Int, configured: Int) -> (engine: EngineV2, bridge: EngineV2Bridge) {
        let engine = EngineV2(
            model: model, layerKinds: model.kinds,
            backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: grant)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: model.kinds),
            sampler: CBv2GreedySampler(),
            detokenizerFactory: CBv2TextDetokenizerFactory(tokenizer: TextTokenizer()),
            schedulerConfig: .init(
                maxConcurrentRequests: configured, maxBatchedTokensPerStep: 8,
                prefillChunkSize: 8, maxWaiting: 8, enablePrefixCache: false),
            admissionConfig: .init(watermarkFraction: 0, elementBytes: 4, fixedBytesPerRequest: 0))
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "ordinary-fixed-workspace",
            tokenizer: TokenizerHandle(TextTokenizer()), eosTokenIds: [],
            maxConcurrentRequests: configured, kvBytesPerToken: rate,
            fixedRequestBytes: engine.resolvedFixedBytesPerRequest)
        return (engine, bridge)
    }

    /// Every event of `stream`, or nil if it hasn't finished within `limit`.
    private static func drain(_ stream: AsyncStream<GenerationEvent>, within limit: Duration) async -> [GenerationEvent]? {
        await withTaskGroup(of: [GenerationEvent]?.self) { group in
            group.addTask {
                var events: [GenerationEvent] = []
                for await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// A token reached the client: a text chunk, or completion tokens in the final usage.
    private static func isToken(_ event: GenerationEvent) -> Bool {
        switch event {
        case .chunk: return true
        case .info(_, let completionTokens, _, _): return completionTokens > 0
        default: return false
        }
    }

    private static func errors(_ events: [GenerationEvent]) -> [String] {
        events.compactMap { event -> String? in
            if case .error(let message) = event { return message } else { return nil }
        }
    }

    private static func finishReason(_ events: [GenerationEvent]) -> String? {
        for event in events {
            if case .info(_, _, _, let reason) = event { return reason }
        }
        return nil
    }

    private func errors(in stream: AsyncStream<GenerationEvent>) async -> [String] {
        var errors: [String] = []
        for await event in stream {
            if case .error(let message) = event { errors.append(message) }
        }
        return errors
    }
}

private final class MemoryConcurrencyModel: CBv2SteppableModel {
    private let model = DeadlineAdmissionFixtureModel()
    var kinds: [CBv2LayerKind] { model.kinds }
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var holdFirstForward: Bool
    private var entered = false

    init(holdFirstForward: Bool = false) { self.holdFirstForward = holdFirstForward }

    var forwardEntered: Bool { lock.withLock { entered } }
    func release() { gate.signal() }

    func forward(tokens: MLXArray, caches: [CBv2AttendingLayerCache]) -> MLXArray {
        let hold = lock.withLock {
            entered = true
            defer { holdFirstForward = false }
            return holdFirstForward
        }
        if hold { _ = gate.wait(timeout: .now() + 30) }
        return model.forward(tokens: tokens, caches: caches)
    }
}

private final class MemoryConcurrencyFixedBackend: CBv2KVBackend {
    let bytesCapacity: Int
    var bytesInUse: Int { 0 }
    init(bytesCapacity: Int) { self.bytesCapacity = bytesCapacity }

    func makeSequenceState(layerKinds: [CBv2LayerKind], promptLength: Int, maxLength: Int)
        throws -> [CBv2SequenceKV?] {
        preconditionFailure("capacity-only fixture must not submit requests")
    }

    func release(_ state: [CBv2SequenceKV?]) {}
}

/// The fixture model, with one forward held: `pauseAtDecode(rows:)` arms it,
/// and the first decode-only step over exactly that many rows (tokens shaped
/// [rows, 1]) blocks until `resume`. So the hold lands at a known point: every
/// row has finished its prefill and sampled its first token.
private final class PausableModel: CBv2SteppableModel {
    private let model = DeadlineAdmissionFixtureModel()
    var kinds: [CBv2LayerKind] { model.kinds }
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var armedRows: Int?
    private var blocked = false

    func pauseAtDecode(rows: Int) { lock.withLock { armedRows = rows } }
    func resume() { gate.signal() }

    func waitUntilPaused(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if lock.withLock({ blocked }) { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return lock.withLock { blocked }
    }

    func forward(tokens: MLXArray, caches: [CBv2AttendingLayerCache]) -> MLXArray {
        let rows = tokens.dim(0), length = tokens.dim(1)
        let hold = lock.withLock { () -> Bool in
            guard let armed = armedRows, rows == armed, length == 1 else { return false }
            armedRows = nil
            blocked = true
            return true
        }
        if hold {
            _ = gate.wait(timeout: .now() + 30)
            lock.withLock { blocked = false }
        }
        return model.forward(tokens: tokens, caches: caches)
    }
}

/// Decodes every token to one character, so streamed tokens become chunks.
private struct TextTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { String(repeating: "x", count: tokenIds.count) }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { "x" }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }
}

/// Collects a stream's events as they arrive.
private final class StreamTally: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [GenerationEvent] = []
    private var done = false
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<GenerationEvent>) {
        task = Task { [self] in
            for await event in stream { lock.withLock { events.append(event) } }
            lock.withLock { done = true }
        }
    }

    func finished(within limit: Duration) async -> [GenerationEvent]? {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if let all = lock.withLock({ done ? events : nil }) { return all }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { done ? events : nil }
    }
}
