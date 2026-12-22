// Copyright © 2026 Eigen Labs.
import Foundation
import Hummingbird
import HummingbirdTesting
import MLXLMCommon
import NIOCore
import Testing

@testable import ProviderCore

#if DEBUG
/// Both request handlers refuse a prompt whose tokenized ids fall outside the
/// model's token table before the engine sees it. The fixture tokenizer emits id
/// 98765 against a 128-row table, so a response may also be checked for the id.
@Suite("Request handlers refuse token ids outside the model's table", .serialized, .timeLimit(.minutes(1)))
struct TokenIDBoundsHandlerTests {
    static let modelID = "fixture-token-bounds"
    static let rows = 128
    static let prompt = [5, 98_765]

    private static func bridge(engine: PrefillScriptEngine, tokenizer: TokenizerHandle,
                               kvBudget: GlobalKVCacheBudget? = nil) -> EngineV2Bridge {
        EngineV2Bridge(engine: engine, modelId: modelID, tokenizer: tokenizer, eosTokenIds: [],
            kvBytesPerToken: 4_000, kvBudget: kvBudget, tokenTableRowCount: rows)
    }

    @Test("the Local API answers with an error and never submits", arguments: [false, true])
    func localAPI(streaming: Bool) async throws {
        let engine = PrefillScriptEngine()
        let tokenizer = TokenizerHandle(CancelledPrefixTokenizer(prompt: Self.prompt))
        let bridge = Self.bridge(engine: engine, tokenizer: tokenizer)
        let app = makeLocalInferenceApplication(config: .init(host: "127.0.0.1", port: 0, authToken: nil),
            defaultMaxTokens: 16,
            acquire: { _ in .init(tokenizer: tokenizer, releaseToken: .init(release: { _ in }, modelId: Self.modelID),
                                  modelType: "llama", engineV2Bridge: bridge) },
            tokenizerProvider: { _ in .init(tokenizer: tokenizer, modelType: "llama") },
            availableModels: { [Self.modelID] }, mtpSlots: { [] })
        let body = #"{"model":"\#(Self.modelID)","messages":[{"role":"user","content":"hi"}],"max_tokens":4,"stream":\#(streaming)}"#
        let (status, text) = try await app.test(.router) { client in
            try await client.execute(uri: "/v1/chat/completions", method: .post,
                headers: [.contentType: "application/json"], body: ByteBuffer(string: body)) { response in
                (response.status, String(buffer: response.body))
            }
        }
        #expect(status != .ok || text.contains("error"), "status \(status): \(text)")
        #expect(!text.contains("98765"), "the refused id is never echoed: \(text)")
        #expect(engine.ordinarySubmissionCount == 0)
        #expect(engine.deadlineRequestIDs.isEmpty)
        await bridge.shutdown()
    }

    @Test("the coordinator handler answers with an inference error and never submits")
    func coordinator() async throws {
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            .init(total: 64 << 30, active: 0, cache: 0, systemAvailable: 64 << 30)
        }
        let hardware = HardwareInfo(machineModel: "Mac14,14", chipName: "Apple M2 Ultra",
            chipFamily: .m2, chipTier: .ultra, memoryGb: 64, memoryAvailableGb: 60,
            cpuCores: .init(total: 24, performance: 16, efficiency: 8),
            gpuCores: 76, memoryBandwidthGbs: 800)
        let loop = try ProviderLoop(config: .init(coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: hardware,
            models: [.init(id: Self.modelID, modelType: "llama", sizeBytes: 1, estimatedMemoryGb: 1)],
            config: .init(provider: .init(name: "token-bounds"), backend: .init(),
                          coordinator: .init(heartbeatIntervalSecs: 60))),
            attestationSigner: nil, kvBudgetForTesting: budget)
        let engine = PrefillScriptEngine()
        let fixtureTokenizer = CancelledPrefixTokenizer(prompt: Self.prompt)
        let tokenizer = TokenizerHandle(fixtureTokenizer)
        let bridge = Self.bridge(engine: engine, tokenizer: tokenizer, kvBudget: budget)
        let runtime = EngineV2Runtime()
        await runtime.register(modelId: Self.modelID, bridge: bridge)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.installModelSlotForTesting(modelId: Self.modelID,
            container: cancelledPrefixContainer(tokenizer: fixtureTokenizer), tokenizer: tokenizer,
            engineV2: bridge,
            sizing: .init(weightsBytes: 0, fp16KVBytesPerToken: 4_000, maxContextLength: 8192,
                          defaultMaxTokens: 4096),
            modelType: "llama")

        let recorder = OutboundRecorder()
        let sender = NodeKeyPair.generate()
        let request = try JSONSerialization.data(withJSONObject: [
            "model": Self.modelID, "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 4, "stream": true, "reasoning_parser": "none",
        ])
        let encrypted = try sender.encrypt(recipientPublicKey: await loop.keyPair.publicKeyBytes, plaintext: request)
        await loop.handleInferenceRequest(requestId: "token-bounds", ciphertext: encrypted,
            senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: nil,
            authenticatedCacheScope: "test-tenant", send: SendHandle(recorder.record))
        let until = ContinuousClock.now + .seconds(5)
        while recorder.errors.isEmpty, !recorder.completed, ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(1))
        }

        #expect(!recorder.errors.isEmpty)
        #expect(!recorder.completed)
        #expect(engine.ordinarySubmissionCount == 0)
        #expect(engine.deadlineRequestIDs.isEmpty)
        await bridge.shutdown()
        _ = await runtime.unregister(modelId: Self.modelID)
    }
}

private final class OutboundRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [OutboundMessage] = []
    func record(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
    var errors: [InferenceFailure] {
        lock.withLock { messages }.compactMap {
            if case .inferenceError(_, let failure, _) = $0 { return failure }
            return nil
        }
    }
    var completed: Bool {
        lock.withLock { messages }.contains { if case .inferenceComplete = $0 { return true }; return false }
    }
}
#endif
