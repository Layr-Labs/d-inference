import Foundation
import Hummingbird
import HummingbirdTesting
import MLXLMCommon
import MLXLMServer
import NIOCore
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

    @Test("this Mac's key names one scope at every start, and another key another one")
    func theKeyNamesTheScope() {
        let (key, other) = (LocalEndpoint.generateToken(), LocalEndpoint.generateToken())
        let scope = LocalCacheScope.scope(authToken: key, environment: [:])
        #expect(scope == LocalCacheScope.scope(authToken: key, environment: [:]))
        #expect(scope != LocalCacheScope.scope(authToken: other, environment: [:]))
        #expect(scope.hasPrefix("local-native-v1-") && scope.count == "local-native-v1-".count + 64)
        #expect(!scope.contains(key.dropFirst(LocalEndpoint.tokenPrefix.count)))
        // Set by hand to its default, in any case.
        for value in ["", " ", "key", " KEY "] {
            #expect(LocalCacheScope.scope(authToken: key, environment: [LocalCacheScope.environmentKey: value]) == scope)
        }
    }

    @Test("without this Mac's own key, or with the switch off, every start has a scope of its own")
    func otherwiseEveryStartHasItsOwnScope() {
        let key = LocalEndpoint.generateToken()
        let cases: [(String?, [String: String])] = [
            (nil, [:]), ("", [:]), ("hunter2", [:]), ("dk-local-short", [:]),
            (key, [LocalCacheScope.environmentKey: "start"]), (key, [LocalCacheScope.environmentKey: "off"]),
        ]
        for (token, environment) in cases {
            let first = LocalCacheScope.scope(authToken: token, environment: environment)
            #expect(first != LocalCacheScope.scope(authToken: token, environment: environment))
            #expect(first.hasPrefix("local-native-") && !first.hasPrefix("local-native-v1-"))
        }
    }

    @Test("the LaunchAgent forwards the switch")
    func launchAgentForwardsTheSwitch() {
        #expect(LocalCacheScope.environmentKey == "DARKBLOOM_LOCAL_CACHE_SCOPE")
        #expect(LaunchAgent.passthroughEnvironment(from: ["DARKBLOOM_LOCAL_CACHE_SCOPE": "start"])
            == ["DARKBLOOM_LOCAL_CACHE_SCOPE": "start"])
    }

    @Test("two starts of the local API with one key send one scope; another key or no key does not")
    func aRestartKeepsTheScope() async throws {
        let (key, other) = (LocalEndpoint.generateToken(), LocalEndpoint.generateToken())
        let native = SaltRecordingEngine()
        for token in [key, key, other, nil, nil] as [String?] { try await serveOnce(token: token, engine: native) }
        let salts = native.salts.compactMap { $0 }
        #expect(salts.count == 5 && salts.allSatisfy { $0.hasPrefix("local-native-") })
        #expect(salts[0] == salts[1])
        #expect(Set(salts).count == 4)
    }

    /// One start of the local API, one chat request, one engine request.
    private func serveOnce(token: String?, engine native: SaltRecordingEngine) async throws {
        let tokenizer = TokenizerHandle(ScopeTokenizer())
        let bridge = EngineV2Bridge(engine: native, modelId: "m", tokenizer: tokenizer, eosTokenIds: [])
        let app = makeLocalInferenceApplication(
            config: .init(host: "127.0.0.1", port: 0, authToken: token), defaultMaxTokens: 32,
            acquire: { id in
                .init(tokenizer: tokenizer, releaseToken: .init(release: { _ in }, modelId: id),
                      modelType: nil, engineV2Bridge: bridge)
            },
            tokenizerProvider: { _ in .init(tokenizer: tokenizer, modelType: nil) },
            availableModels: { ["m"] }, mtpSlots: { [] })
        try await app.test(.router) { client in
            var headers: HTTPFields = [.contentType: "application/json"]
            if let token { headers[.authorization] = "Bearer " + token }
            try await client.execute(
                uri: "/v1/chat/completions", method: .post, headers: headers,
                body: ByteBuffer(string: #"{"model":"m","messages":[{"role":"user","content":"hi"}]}"#)
            ) { #expect($0.status == .ok, "\(String(buffer: $0.body))") }
        }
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
