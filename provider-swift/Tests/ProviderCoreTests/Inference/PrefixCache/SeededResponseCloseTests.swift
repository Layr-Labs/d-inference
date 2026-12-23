import Foundation
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

#if DEBUG
/// The path a connected Mac serves: a sealed coordinator request through
/// `handleInferenceRequest`, a real engine and a real encrypted store, whose
/// writer the test holds.
@Suite("A connected Mac reports a seeded answer before its prompt is saved", .serialized)
struct SeededResponseCloseTests {
    private final class Outbox: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [OutboundMessage] = []
        func record(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }

        var usage: UsageInfo? {
            lock.withLock {
                messages.lazy.compactMap { if case .inferenceComplete(_, let usage, _, _, _) = $0 { usage } else { nil } }.first
            }
        }
        /// The coordinator's view of a request's end, in order.
        var ending: [String] {
            lock.withLock {
                messages.compactMap { message in
                    switch message {
                    case .inferenceComplete: "complete"
                    case .inferenceError: "error"
                    case .prefixCacheReady, .prefixCacheReadyV2: "saved"
                    case .serviceReservationReleased: "released"
                    default: nil
                    }
                }
            }
        }
    }

    private func eventually(within seconds: Double = 8, _ condition: () -> Bool) async throws -> Bool {
        let limit = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < limit {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    @Test(arguments: [true, false])
    func theCompletionLeavesWhileTheSaveIsHeld(endsBeforeSave: Bool) async throws {
        let fixture = try SSDHybridCheckpointTestFixture(paged: true)
        defer { fixture.remove() }
        let store = try fixture.makeStore(useGlobalBudget: false)
        let writing = CancelledPrefixBarrier(), save = DispatchSemaphore(value: 0)
        store.pipeline.shutdown()
        store.pipeline = BoundedSingleConsumerPipeline(
            capacity: 4, onDropped: { store.settle($0, positions: []) },
            consume: { job in
                writing.signal()
                func hold() { _ = save.wait(timeout: .now() + 20) }
                hold()
                await store.write(job)
            })
        let model = CancelledPrefixModel()
        let tokenizer = CancelledPrefixTokenizer(prompt: fixture.tokens)
        let engine = EngineV2(
            model: model, layerKinds: model.kinds,
            backend: try PagedKVBackend(layerKinds: model.kinds, config: .init(
                capacityBytes: 128 << 20, dtype: .float32, maxPrefillChunk: 256,
                segmentSizeBytes: 64 << 10, layerDTypes: [.float32])),
            cacheProvider: CBv2LayerCacheBank(layerKinds: model.kinds),
            detokenizerFactory: CBv2TextDetokenizerFactory(tokenizer: tokenizer),
            schedulerConfig: .init(
                maxConcurrentRequests: 2, maxBatchedTokensPerStep: 256,
                prefillChunkSize: 256, maxWaiting: 4, enablePrefixCache: true),
            completePrefixCache: store)
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "fixture-model", tokenizer: TokenizerHandle(tokenizer),
            eosTokenIds: [], prefillDeadlineMode: .off, kvBytesPerToken: 512, kvBudget: fixture.budget,
            ssdHybridCheckpointStore: store, kvBackendKind: .paged,
            terminalBeforeCheckpointPublication: endsBeforeSave)
        let runtime = EngineV2Runtime()
        await runtime.register(modelId: "fixture-model", bridge: bridge)
        let loop = try ProviderLoop(config: .init(
            coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: HardwareInfo(
                machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                memoryGb: 64, memoryAvailableGb: 64, cpuCores: .init(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40, memoryBandwidthGbs: 546),
            models: [],
            config: .init(provider: .init(name: "seeded-close"), backend: .init(),
                coordinator: .init(heartbeatIntervalSecs: 60))),
            attestationSigner: nil, kvBudgetForTesting: fixture.budget)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.installModelSlotForTesting(
            modelId: "fixture-model", container: cancelledPrefixContainer(tokenizer: tokenizer),
            tokenizer: TokenizerHandle(tokenizer), engineV2: bridge,
            sizing: .init(weightsBytes: 0, fp16KVBytesPerToken: 512, maxContextLength: 8192, defaultMaxTokens: 4096))
        func finish() async {
            for _ in 0..<8 { save.signal() }
            await bridge.shutdown()
            _ = await runtime.unregister(modelId: "fixture-model")
        }
        func send(_ id: String) async throws -> (outbox: Outbox, reservation: String) {
            let sender = NodeKeyPair.generate(), outbox = Outbox(), reservation = UUID().uuidString.lowercased()
            let body = try JSONSerialization.data(withJSONObject: [
                "model": "fixture-model", "messages": [["role": "user", "content": "fixture"]],
                "temperature": 0.7, "seed": 42, "max_tokens": 4, "stream": true, "reasoning_parser": "none",
            ])
            await loop.handleInferenceRequest(
                requestId: id,
                ciphertext: try sender.encrypt(recipientPublicKey: await loop.keyPair.publicKeyBytes, plaintext: body),
                senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: "nonce-\(id)",
                authenticatedCacheScope: "tenant-a", prefixCacheProtocol: 2, cacheReceiptBoundaryMode: "checkpoint",
                serviceReservationID: reservation, send: SendHandle(outbox.record))
            return (outbox, reservation)
        }
        do {
            let first = try await send("first")
            #expect(await writing.wait(), "the prompt's save has started")
            // With the switch off, the completion waits: half a second shows it.
            let completed = try await eventually(within: endsBeforeSave ? 8 : 0.5) { !first.outbox.ending.isEmpty }
            #expect(completed == endsBeforeSave)
            #expect(first.outbox.ending == (endsBeforeSave ? ["complete"] : []))
            #expect(store.stats().filesWritten == 0)
            // The Mac still holds the request's service share for the save.
            #expect(fixture.budget.serviceBudget.snapshot().reservations.map(\.id) == [first.reservation])

            for _ in 0..<8 { save.signal() }
            #expect(try await eventually { Set(first.outbox.ending) == ["complete", "saved", "released"] })
            if endsBeforeSave { #expect(first.outbox.ending.first == "complete") }
            let usage = try #require(first.outbox.usage)
            #expect(usage.promptTokens == UInt64(fixture.tokens.count) && usage.completionTokens == 4)
            #expect(usage.cachedTokens == 0)
            #expect(store.stats().filesWritten > 0)
            #expect(FileManager.default.fileExists(atPath: fixture.file(store, position: 512).path))
            #expect(fixture.budget.serviceBudget.count == 0)

            // The save is whole: the same request now restores it.
            let second = try await send("second")
            #expect(try await eventually { second.outbox.usage != nil })
            #expect(second.outbox.usage?.cachedTokens == 512)
            #expect(second.outbox.usage?.completionTokens == 4)
        } catch {
            await finish()
            throw error
        }
        await finish()
        #expect(await bridge._testLivePumpCount() == 0)
    }
}
#endif
