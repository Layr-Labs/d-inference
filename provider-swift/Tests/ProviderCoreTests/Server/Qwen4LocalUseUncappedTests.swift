// Copyright © 2026 Eigen Labs.
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import MLXLMCommon
import NIOCore
import Testing

@testable import ProviderCore

#if DEBUG
/// Qwen4's network limit (`Qwen4NetworkPolicy`) never counts a request on the Mac's own local API: loopback without a
/// key, or a key-protected listener (the `--bind` LAN / Tailscale form). The fixture is a capped Qwen4-type slot as on
/// an M5 Ultra (the ceiling adopted on its bridge; the process ceiling and edge counter overridden), served in-process
/// on 127.0.0.1, port 0. The server's tasks inherit the overrides; the process-wide counter is checked too, unchanged.
@Suite("Qwen4 local use is never counted against the network limit", .serialized, .timeLimit(.minutes(1)))
struct Qwen4LocalUseUncappedTests {
    static let modelID = "fixture-qwen4-local"
    static let otherQwen4 = "fixture-qwen4-other"
    /// A throwaway literal, not a secret.
    static let localKey = "test-local-key-not-a-secret"
    static let ultra = Qwen4NetworkPolicy.Ceiling(limit: 4, counterOn: true)

    private func waitUntil(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(1)) }
    }

    /// Sends one local chat request for the fixture to a listener with local key `key` (nil: loopback, no key), with
    /// `send` as its Bearer key (nil: none). When it reaches the engine, runs `during` while the request is in flight,
    /// then finishes it. Returns the status and how many requests reached the engine.
    private func local(key: String?, send: String?, edge: Qwen4NetworkPolicy.EdgeCounter,
                       during: @escaping @Sendable () async throws -> Void = {}) async throws
        -> (status: HTTPResponse.Status, submitted: Int)
    {
        let id = Self.modelID
        let engine = PrefillScriptEngine()
        let tokenizer = TokenizerHandle(CancelledPrefixTokenizer(prompt: [1, 2, 3]))
        let bridge = EngineV2Bridge(engine: engine, modelId: id, tokenizer: tokenizer, eosTokenIds: [])
        await bridge.adoptQwen4NetworkCeiling(Self.ultra)
        let app = makeLocalInferenceApplication(config: .init(host: "127.0.0.1", port: 0, authToken: key),
            defaultMaxTokens: 16,
            acquire: { _ in .init(tokenizer: tokenizer, releaseToken: .init(release: { _ in }, modelId: id),
                                  modelType: "qwen4_moe", engineV2Bridge: bridge) },
            tokenizerProvider: { _ in .init(tokenizer: tokenizer, modelType: "qwen4_moe") },
            availableModels: { [id] }, mtpSlots: { [] })
        let headers: HTTPFields = send.map { [.contentType: "application/json", .authorization: "Bearer \($0)"] }
            ?? [.contentType: "application/json"]
        let body = ByteBuffer(string: #"{"model":"\#(id)","messages":[{"role":"user","content":"hi"}],"max_tokens":1}"#)
        let reachesEngine = key == nil || send == key
        do {
            let status: HTTPResponse.Status = try await Qwen4NetworkPolicy.$ceilingOverride.withValue(Self.ultra) {
                try await Qwen4NetworkPolicy.$edgeOverride.withValue(edge) {
                    try await app.test(.ahc()) { client in
                        async let response = client.execute(uri: "/v1/chat/completions", method: .post,
                                                            headers: headers, body: body)
                        if reachesEngine {
                            try await waitUntil { !engine.continuations.isEmpty }
                            try await during()
                            let continuation = try #require(engine.continuations.first)
                            continuation.yield(.delta(text: "a", tokens: [5], logprobs: nil))
                            continuation.yield(.finished(reason: .length,
                                usage: .init(promptTokens: 3, completionTokens: 1)))
                            continuation.finish()
                        }
                        return try await response.status
                    }
                }
            }
            let submitted = engine.ordinarySubmissionCount
            await bridge.shutdown()
            return (status, submitted)
        } catch {
            await bridge.shutdown()
            throw error
        }
    }

    /// (i) With the Mac's network limit full, a local request on either listener runs to completion, and neither the
    /// network counter nor the process-wide one moves.
    @Test(arguments: [false, true])
    func aLocalRequestRunsWithTheNetworkLimitFull(keyProtected: Bool) async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let network = (0..<4).compactMap { _ in edge.tryAcquire(model: Self.modelID, limit: Self.ultra.limit) }
        #expect(network.count == 4, "the network limit is full")
        #expect(edge.tryAcquire(model: Self.modelID, limit: Self.ultra.limit) == nil, "a 5th network request is refused")
        let processWide = Qwen4NetworkPolicy.edge.total
        let key = keyProtected ? Self.localKey : nil
        let run = try await local(key: key, send: key, edge: edge) {
            #expect(edge.total == 4 && edge.count(Self.modelID) == 4, "the local request took no network slot")
            #expect(Qwen4NetworkPolicy.edge.total == processWide)
        }
        #expect(run.status == .ok, "a local request runs with the network limit full")
        #expect(run.submitted == 1)
        #expect(edge.total == 4)
        #expect(Qwen4NetworkPolicy.edge.total == processWide)
        network.forEach { $0.release() }
        #expect(edge.total == 0)
    }

    /// (ii) With a local request in flight, the network still admits requests up to the limit (and not past it);
    /// (iii) the Qwen4 row's advertised cap is the same with and without the local request.
    @Test(arguments: [false, true])
    func aLocalRequestInFlightTakesNoNetworkSlot(keyProtected: Bool) async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        // One network request for another Qwen4-type model on this Mac: this row's shared remainder is 3.
        let other = try #require(edge.tryAcquire(model: Self.otherQwen4, limit: Self.ultra.limit))
        let row: @Sendable () -> Int = {
            Qwen4NetworkPolicy.qwen4MaxConcurrency(8, modelId: Self.modelID, ceiling: Self.ultra, edge: edge)
        }
        let before = row()
        #expect(before == 3)
        let key = keyProtected ? Self.localKey : nil
        let run = try await local(key: key, send: key, edge: edge) {
            #expect(row() == before, "the row's cap is the same with a local request in flight")
            let admitted = (0..<3).compactMap { _ in edge.tryAcquire(model: Self.modelID, limit: Self.ultra.limit) }
            #expect(admitted.count == 3 && edge.total == Self.ultra.limit, "the network admits up to the limit")
            #expect(edge.tryAcquire(model: Self.modelID, limit: Self.ultra.limit) == nil, "and not past it")
            admitted.forEach { $0.release() }
            #expect(row() == before)
        }
        #expect(run.status == .ok)
        #expect(row() == before)
        other.release()
        #expect(edge.total == 0)
    }

    /// (iv) On a key-protected listener a request without the key, or with a wrong one, is refused by the key gate
    /// before any engine work, and is never counted.
    @Test(arguments: ["", "wrong-key-not-a-secret"])
    func anUnauthenticatedRequestIsRefusedByTheKeyGateAndNeverCounted(sent: String) async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let network = (0..<2).compactMap { _ in edge.tryAcquire(model: Self.modelID, limit: Self.ultra.limit) }
        let processWide = Qwen4NetworkPolicy.edge.total
        let run = try await local(key: Self.localKey, send: sent.isEmpty ? nil : sent, edge: edge)
        #expect(run.status == .unauthorized)
        #expect(run.submitted == 0)
        #expect(edge.total == 2)
        #expect(Qwen4NetworkPolicy.edge.total == processWide)
        network.forEach { $0.release() }
        #expect(edge.total == 0)
    }
}
#endif
