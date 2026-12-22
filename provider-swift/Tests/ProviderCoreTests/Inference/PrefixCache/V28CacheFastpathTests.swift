import Darwin
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

private final class V28FastpathStubEngine: CBv2Engine, @unchecked Sendable {
    private let lock = NSLock()
    private var _submitted: [CBv2Request] = []
    private var _residentProbeCount = 0
    private var continuations: [CBv2RequestID: AsyncStream<CBv2Event>.Continuation] = [:]
    private let residentCandidate: CBv2ResidentPrefixCandidate?

    init(residentCandidate: CBv2ResidentPrefixCandidate? = nil) {
        self.residentCandidate = residentCandidate
    }

    var submitted: [CBv2Request] { lock.withLock { _submitted } }
    var residentProbeCount: Int { lock.withLock { _residentProbeCount } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        lock.withLock {
            _submitted.append(request)
            continuations[request.id] = continuation
        }
        return stream
    }

    func finish(requestID: CBv2RequestID, reason: CBv2FinishReason = .stop, usage: CBv2Usage) {
        let continuation = lock.withLock { continuations.removeValue(forKey: requestID) }
        continuation?.yield(.finished(reason: reason, usage: usage))
        continuation?.finish()
    }

    func closeWithoutTerminal(requestID: CBv2RequestID) {
        let continuation = lock.withLock { continuations.removeValue(forKey: requestID) }
        continuation?.finish()
    }

    func residentPrefixCandidate(for request: CBv2Request) -> CBv2ResidentPrefixCandidate? {
        lock.withLock { _residentProbeCount += 1 }
        return residentCandidate
    }

    func cancel(_ id: CBv2RequestID) {}

    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: 0, waitingRequests: 0,
            kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }

    func updateKVBytesCapacity(_ bytes: Int) {}
    func shutdown() async {}
}

private struct V28FastpathStubTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        Array(repeating: 1, count: text.count)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { "t\($0)" }.joined()
    }

    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        [1, 2, 3]
    }
}

private final class V28MessageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [OutboundMessage] = []

    func append(_ message: OutboundMessage) {
        lock.withLock { values.append(message) }
    }

    var snapshot: [OutboundMessage] {
        lock.withLock { values }
    }
}

private final class V28CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    func increment() { lock.withLock { _count += 1 } }
    var count: Int { lock.withLock { _count } }
}

@Suite("v28 cache fast-path: write budget, token-1 lookup, early terminal, ZDR isolation, event telemetry")
struct V28CacheFastpathTests {
    private func temporaryRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("v28-fastpath-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - 1. SSDWriteBudget zero contention

    @Test("SSDWriteBudget serializes concurrent advisory and consuming callers with zero spurious rate limits")
    func writeBudgetConcurrentAdvisoryAndConsumeNoSpuriousRejects() async throws {
        let root = try temporaryRoot("budget-contention")
        defer { try? FileManager.default.removeItem(at: root) }

        let instances = try (0..<4).map { _ in try SSDWriteBudget(root: root) }
        let cap = 1_000_000
        let totalConsumers = 64
        let chargeBytes = 10_000 // 64 * 10_000 = 640_000 < 1_000_000

        let results = await withTaskGroup(of: (isConsume: Bool, ok: Bool).self) { group in
            for i in 0..<totalConsumers {
                let budget = instances[i % instances.count]
                group.addTask {
                    (true, budget.admit(bytes: chargeBytes, capBytesPerDay: cap, now: 100, consume: true))
                }
            }
            for i in 0..<128 {
                let budget = instances[i % instances.count]
                group.addTask {
                    // Advisory checks must never fail with EWOULDBLOCK while budget has room.
                    (false, budget.admit(bytes: chargeBytes, capBytesPerDay: cap, now: 100, consume: false))
                }
            }
            var consumeAccepted = 0
            var advisoryAccepted = 0
            for await (isConsume, ok) in group where ok {
                if isConsume { consumeAccepted += 1 } else { advisoryAccepted += 1 }
            }
            return (consumeAccepted, advisoryAccepted)
        }

        #expect(results.0 == totalConsumers, "all in-cap concurrent consuming calls must succeed without contention")
        #expect(results.1 == 128, "all in-cap concurrent advisory checks must succeed without flock contention")
        // Remaining budget must equal exact cap - 640_000 = 360_000.
        #expect(instances[0].admit(bytes: 360_000, capBytesPerDay: cap, now: 100, consume: true))
        #expect(!instances[1].admit(bytes: 1, capBytesPerDay: cap, now: 100, consume: false))
        #expect(!instances[2].admit(bytes: 1, capBytesPerDay: cap, now: 100, consume: true))
    }

    @Test("SSDWriteBudget bounded flock retry survives brief cross-process lock holds")
    func writeBudgetBoundedFlockRetrySucceedsAfterBriefHold() throws {
        let root = try temporaryRoot("budget-brief-flock")
        defer { try? FileManager.default.removeItem(at: root) }
        let budget = try SSDWriteBudget(root: root)
        let fd = open(root.appendingPathComponent(".write-budget").path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)

        // Release the external flock from a dedicated OS thread rather than
        // Swift's cooperative pool so parallel test load cannot starve the
        // unlocker while `budget.admit` retries in `usleep`.
        let started = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            started.signal()
            usleep(5_000)
            _ = flock(fd, LOCK_UN)
            close(fd)
            released.signal()
        }
        started.wait()
        let admitted = budget.admit(bytes: 40, capBytesPerDay: 100, now: 0, consume: true)
        released.wait()
        #expect(admitted, "brief external flock hold within retry window must succeed")
        #expect(!budget.admit(bytes: 61, capBytesPerDay: 100, now: 0, consume: false))
        #expect(budget.admit(bytes: 60, capBytesPerDay: 100, now: 0, consume: false))
    }

    // MARK: - 2. Token-1 prefix_cache_lookup_v2 emission & idempotency

    @Test("onPrefillCompleted emits prefix_cache_lookup_v2 at Token 1, unlocks ready receipts before finish, and is idempotent at .finished")
    func token1LookupUnlocksReadyBeforeFinishAndIsIdempotent() async throws {
        let capability = PrefixCacheV2Capability(
            modelId: "gemma-4-26b-qat-4bit",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            blockHashVersion: "dbk3",
            blockSize: 256,
            cacheEpoch: "22222222-2222-2222-2222-222222222222",
            enabled: true,
            ready: true)
        let sequencer = PrefixCacheEvidenceSequencer(tier: .ssd) { capability }
        defer { sequencer.shutdown() }

        let messages = V28MessageRecorder()
        let callbacks = try #require(
            sequencer.callbacks(
                requestID: "req-token1",
                nonce: "nonce-token1",
                send: SendHandle(messages.append)))
        let signal = EngineV2RequestUsageSignal(
            onLookupResolved: callbacks.lookup,
            onCacheReady: callbacks.ready)

        let hashes = [Data(repeating: 1, count: 32), Data(repeating: 2, count: 32)]
        let anchors = [
            PrefixCacheAnchor(chainHash: String(repeating: "01", count: 32), tokenCount: 256),
            PrefixCacheAnchor(chainHash: String(repeating: "02", count: 32), tokenCount: 512),
        ]
        signal.record(stageResult: SSDPrefixCacheStageResult(
            disposition: .staged(matchedTokens: 512, expectedPrefillTokensSaved: 512, shortenedByCorruption: false),
            stageMs: 2.0,
            chainHashes: hashes,
            blockSize: 256))

        let engine = V28FastpathStubEngine()
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(V28FastpathStubTokenizer()),
            eosTokenIds: [],
            prefillDeadlineMode: .off)

        let stream = await bridge.submitTokenized(
            promptTokens: Array(repeating: 7, count: 520),
            request: ChatCompletionRequest(
                model: "gemma-4-26b-qat-4bit",
                messages: [ChatMessage(role: "user", content: "hi")],
                max_tokens: 16),
            requestId: "req-token1",
            usageSignal: signal)

        let submitted = try #require(engine.submitted.first)
        // Simulate a ready receipt arriving before prefill completes: it must wait for lookup.
        callbacks.ready(PrefixCacheReadyResult(
            readyTokens: 512, requiredRecomputeTokens: 0, expectedPrefillTokensSaved: 512,
            tier: .ssd, stageMs: 2.0, finalAnchor: anchors.last, readyAnchors: anchors))

        let prefillUsage = CBv2Usage(
            promptTokens: 520,
            completionTokens: 0,
            prefixCacheHitTokens: 512,
            prefixCacheOutcome: .hit,
            prefixCacheTier: .snapshot,
            prefixCacheMatchedTokens: 512,
            prefixCachePrefillTokensSaved: 512)
        // Token 1: invoke onPrefillCompleted while decode is still running (.finished has NOT been sent).
        submitted.onPrefillCompleted?(prefillUsage)

        let deadline = ContinuousClock.now + .seconds(3)
        while messages.snapshot.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let midDecode = messages.snapshot
        #expect(midDecode.count == 2, "lookup and buffered ready must both emit at Token 1 before decode ends")
        if case .prefixCacheLookupV2(let lookup) = midDecode.first {
            #expect(lookup.outcome == .hit)
            #expect(lookup.matchedAnchor?.tokenCount == 512)
            #expect(lookup.expectedPrefillTokensSaved == 512)
        } else {
            Issue.record("expected prefixCacheLookupV2 first")
        }
        if case .prefixCacheReadyV2(let ready) = midDecode.last {
            #expect(ready.readyAnchors.last?.tokenCount == 512)
        } else {
            Issue.record("expected prefixCacheReadyV2 unlocked immediately after Token-1 lookup")
        }

        // Now finish decode; .finished calls usageSignal.record again and MUST NOT duplicate lookup.
        engine.finish(
            requestID: submitted.id,
            reason: .stop,
            usage: CBv2Usage(
                promptTokens: 520,
                completionTokens: 16,
                prefixCacheHitTokens: 512,
                prefixCacheOutcome: .hit,
                prefixCacheTier: .snapshot,
                prefixCacheMatchedTokens: 512,
                prefixCachePrefillTokensSaved: 512))
        for await _ in stream {}
        try await Task.sleep(for: .milliseconds(20))

        let lookupCount = messages.snapshot.filter {
            if case .prefixCacheLookupV2 = $0 { return true }
            return false
        }.count
        #expect(lookupCount == 1, "terminal record must be an idempotent no-op for lookup emission")
        await bridge.shutdown()
    }

    @Test("cancelled-before-Token-1 and adoption-failure paths emit exactly one lookup")
    func cancelledBeforeToken1AndAdoptionFailureEmitOnce() async throws {
        // Path A: cancelled/closed before Token 1 (onPrefillCompleted never called)
        let cancelLookups = V28CounterBox()
        let cancelSignal = EngineV2RequestUsageSignal(onLookupResolved: { _ in cancelLookups.increment() })
        let cancelEngine = V28FastpathStubEngine()
        let cancelBridge = EngineV2Bridge(
            engine: cancelEngine,
            modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(V28FastpathStubTokenizer()),
            eosTokenIds: [],
            prefillDeadlineMode: .off)
        let cancelStream = await cancelBridge.submitTokenized(
            promptTokens: Array(repeating: 3, count: 64),
            request: ChatCompletionRequest(model: "gemma-4-26b-qat-4bit", messages: []),
            requestId: "req-cancel-early",
            usageSignal: cancelSignal)
        let cancelReq = try #require(cancelEngine.submitted.first)
        cancelEngine.closeWithoutTerminal(requestID: cancelReq.id)
        for await _ in cancelStream {}
        #expect(cancelLookups.count == 1)
        #expect(cancelSignal.lookupResult?.outcome == .skippedPolicy)
        await cancelBridge.shutdown()

        // Path B: adoption failure at Token 1 + terminal .finished
        let failLookups = V28CounterBox()
        let failSignal = EngineV2RequestUsageSignal(onLookupResolved: { _ in failLookups.increment() })
        failSignal.recordPrefillCompletion(
            usage: CBv2Usage(
                promptTokens: 512,
                completionTokens: 0,
                prefixCacheOutcome: .adoptionFailed),
            fallbackTier: .ssd)
        failSignal.record(
            usage: CBv2Usage(
                promptTokens: 512,
                completionTokens: 4,
                prefixCacheOutcome: .adoptionFailed),
            fallbackTier: .ssd)
        #expect(failLookups.count == 1)
        #expect(failSignal.lookupResult?.outcome == .skippedPolicy)
        #expect(failSignal.prefixCacheHitTokens == 0)

        // Path C: bare .disabled onPrefillCompleted defers cleanly to .finished
        let deferredLookups = V28CounterBox()
        let deferredSignal = EngineV2RequestUsageSignal(onLookupResolved: { _ in deferredLookups.increment() })
        deferredSignal.recordPrefillCompletion(
            usage: CBv2Usage(promptTokens: 512, completionTokens: 0),
            fallbackTier: .ssd)
        #expect(deferredLookups.count == 0)
        deferredSignal.record(
            usage: CBv2Usage(
                promptTokens: 512, completionTokens: 1,
                prefixCacheHitTokens: 256, prefixCacheOutcome: .hit,
                prefixCacheTier: .snapshot, prefixCacheMatchedTokens: 256,
                prefixCachePrefillTokensSaved: 256),
            fallbackTier: .ssd)
        #expect(deferredLookups.count == 1)
        #expect(deferredSignal.lookupResult?.outcome == .hit)
    }

    // MARK: - 3. terminalBeforePublication default ON

    @Test("terminalBeforePublication defaults on, for seeded requests too")
    func terminalBeforePublicationDefaultsOn() async throws {
        #expect(SSDPrefixCachePolicy.terminalBeforePublication(environment: [:]))
        #expect(!SSDPrefixCachePolicy.terminalBeforePublication(
            environment: [SSDPrefixCachePolicy.terminalBeforePublicationFlag: "0"]))

        let engine = V28FastpathStubEngine()
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(V28FastpathStubTokenizer()),
            eosTokenIds: [],
            prefillDeadlineMode: .off)

        let unseededStream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: ChatCompletionRequest(model: "gemma-4-26b-qat-4bit", messages: []),
            requestId: "req-unseeded")
        let seededStream = await bridge.submitTokenized(
            promptTokens: [1, 2, 3],
            request: ChatCompletionRequest(model: "gemma-4-26b-qat-4bit", messages: [], seed: 42),
            requestId: "req-seeded")

        let requests = engine.submitted
        try #require(requests.count == 2)
        #expect(requests[0].terminalPrecedesCheckpointPublication)
        #expect(requests[1].terminalPrecedesCheckpointPublication)
        #expect(requests[0].sampling.randomStream == nil)
        #expect(requests[1].sampling.randomStream
            == EngineV2Bridge.stableSeededRawId(seed: 42, promptTokens: [1, 2, 3]))

        for req in requests {
            engine.finish(requestID: req.id, usage: CBv2Usage(promptTokens: 3, completionTokens: 1))
        }
        for await _ in unseededStream {}
        for await _ in seededStream {}
        await bridge.shutdown()
    }

    // MARK: - 4. gemma-4-26b-8bit, ZDR isolation & Nemotron Super durable default

    @Test("gemma-4-26b-8bit defaults on, Nemotron Super keeps durable SSD default, and ZDR memory_only stays isolated")
    func gemma8BitAndZDRIsolationAndSuperDurableDefault() async throws {
        #expect(PrefixCachePolicy.isEnabled(modelId: "gemma-4-26b-8bit", environment: [:]))
        #expect(!PrefixCachePolicy.isEnabled(
            modelId: "gemma-4-26b-8bit",
            environment: [PrefixCachePolicy.environmentFlag: "0"]))

        // Nemotron Super durable SSD identity stays active under default environment.
        let superIdentity = NemotronSuperLocalPrefixCache.RoutingIdentity(
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractID: String(repeating: "b", count: 64))
        #expect(NemotronSuperLocalPrefixCache.durableIdentity(
            environment: [:],
            modelID: NemotronSuperServingPolicy.modelID,
            routingIdentity: superIdentity) == superIdentity)

        // ZDR MemoryOnlyCheckpointTier stays attached when DARKBLOOM_PREFIX_CACHE_MEMORY=1
        // on a slot without a shared resident backend, and detaches when a shared resident
        // backend is actually attached so memory_only never touches shared RAM L1.
        #expect(MemoryOnlyPrefixCachePolicy.attachesTier(
            excludedModel: false,
            sharedResident: false,
            environment: [PrefixCachePolicy.memoryEnvironmentFlag: "1"]))
        #expect(!MemoryOnlyPrefixCachePolicy.attachesTier(
            excludedModel: false,
            sharedResident: true,
            environment: [PrefixCachePolicy.memoryEnvironmentFlag: "1"]))

        // Defense-in-depth: a memory_only submission never probes shared residentPrefixCandidate.
        let engine = V28FastpathStubEngine(
            residentCandidate: CBv2ResidentPrefixCandidate(matchedTokens: 256, prefillTokensSaved: 256))
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: "gemma-4-26b-8bit",
            tokenizer: TokenizerHandle(V28FastpathStubTokenizer()),
            eosTokenIds: [],
            prefillDeadlineMode: .off)
        let stream = await bridge.submitTokenized(
            promptTokens: Array(repeating: 9, count: 300),
            request: ChatCompletionRequest(model: "gemma-4-26b-8bit", messages: []),
            requestId: "req-zdr",
            cachePolicy: .memoryOnly)
        let req = try #require(engine.submitted.first)
        #expect(engine.residentProbeCount == 0, "memory_only request must never probe shared resident L1")
        engine.finish(requestID: req.id, usage: CBv2Usage(promptTokens: 300, completionTokens: 1))
        for await _ in stream {}
        await bridge.shutdown()
    }

    // MARK: - 5. Event-driven SSD telemetry hooks

    @Test("SSD stats boxes trigger event-driven callbacks on writes/evictions only and respect observer tokens")
    func eventDrivenSSDTelemetryHooks() {
        let hybridBox = SSDHybridCheckpointStatsBox()
        let hybridFires = V28CounterBox()
        let token1 = hybridBox.setOnWriteOrEvict { hybridFires.increment() }
        hybridBox.update { $0.misses += 1; $0.stages += 1 }
        #expect(hybridFires.count == 0, "reads/misses must not trigger write/evict publish")
        hybridBox.update { $0.filesWritten += 1; $0.bytesWritten += 4096 }
        #expect(hybridFires.count == 1)
        hybridBox.update { $0.evictions += 1 }
        #expect(hybridFires.count == 2)
        hybridBox.update { $0.writesDropped += 1 }
        #expect(hybridFires.count == 3)
        // Replacing the observer and clearing the old token must NOT clear the new observer.
        let hybridFires2 = V28CounterBox()
        let token2 = hybridBox.setOnWriteOrEvict { hybridFires2.increment() }
        hybridBox.clearOnWriteOrEvict(token: token1)
        hybridBox.update { $0.corruptDropped += 1 }
        #expect(hybridFires.count == 3)
        #expect(hybridFires2.count == 1)
        hybridBox.clearOnWriteOrEvict(token: token2)
        hybridBox.update { $0.filesWritten += 1 }
        #expect(hybridFires2.count == 1)

        let attnBox = SSDPrefixCacheStatsBox()
        let attnFires = V28CounterBox()
        let aToken1 = attnBox.setOnWriteOrEvict { attnFires.increment() }
        attnBox.add(hits: 1, misses: 1, stages: 1)
        #expect(attnFires.count == 0)
        attnBox.add(blocksWritten: 2, bytesWritten: 8192)
        #expect(attnFires.count == 1)
        attnBox.add(evictions: 1)
        #expect(attnFires.count == 2)
        attnBox.add(ttlExpired: 1)
        #expect(attnFires.count == 3)
        attnBox.clearOnWriteOrEvict(token: aToken1)
        attnBox.add(blocksWritten: 1)
        #expect(attnFires.count == 3)
    }
}
