import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// The local API's engine partitions prefix reuse by its application scope for every model, not diffusion only:
/// the scope reaches the native request as its cache salt.
@Suite("Local prefix-cache scope")
struct LocalCacheScopeTests {
    @Test("a local request for a non-diffusion model carries the local application's cache scope",
          arguments: ["gpt_oss", nil] as [String?])
    func localRequestUsesTheLocalScope(modelType: String?) async throws {
        let native = SaltRecordingEngine()
        let tokenizer = TokenizerHandle(ScopeTokenizer())
        let bridge = EngineV2Bridge(engine: native, modelId: "m", tokenizer: tokenizer, eosTokenIds: [])
        let engine = MultiModelBatchSchedulerEngine(
            acquire: { id in
                .init(tokenizer: tokenizer, releaseToken: .init(release: { _ in }, modelId: id),
                      modelType: modelType, engineV2Bridge: bridge)
            },
            tokenizerProvider: { _ in .init(tokenizer: tokenizer, modelType: modelType) },
            availableModels: { ["m"] },
            nativeLocalCacheScope: "local-native-fixture")
        try await complete(MLXOpenAIService(engine: engine))
        #expect(native.salts == ["local-native-fixture"])
        await bridge.shutdown()
    }

    @Test("an engine without a local scope keeps its own scope, and leaves an empty one unsalted",
          arguments: ["tenant-a", ""])
    func requestScopeIsUnchanged(scope: String) async throws {
        let native = SaltRecordingEngine()
        let tokenizer = TokenizerHandle(ScopeTokenizer())
        let bridge = EngineV2Bridge(engine: native, modelId: "m", tokenizer: tokenizer, eosTokenIds: [])
        let engine = MultiModelBatchSchedulerEngine(
            registryProvider: { ["m": .init(tokenizer: tokenizer, engineV2Bridge: bridge)] }, cacheScope: scope)
        try await complete(MLXOpenAIService(engine: engine))
        #expect(native.salts == [scope.isEmpty ? nil : scope])
        await bridge.shutdown()
    }

    private func complete(_ service: MLXOpenAIService) async throws {
        let response = try await service.createChatCompletion(request: .init(
            model: "m", messages: [.init(role: .user, content: .text("hi"))]))
        #expect(response.usage.promptTokens == 3)
    }
}

/// Records each native request's cache salt and answers it at once.
private final class SaltRecordingEngine: CBv2Engine, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String?] = []

    var salts: [String?] { lock.withLock { recorded } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        lock.withLock { recorded.append(request.cacheSalt) }
        return AsyncStream { continuation in
            continuation.yield(.delta(text: "OK", tokens: [9], logprobs: nil))
            continuation.yield(.finished(reason: .stop, usage: .init(promptTokens: 3, completionTokens: 1)))
            continuation.finish()
        }
    }
    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        .init(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}
}

private struct ScopeTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [1, 2, 3] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "OK" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] { [1, 2, 3] }
}
