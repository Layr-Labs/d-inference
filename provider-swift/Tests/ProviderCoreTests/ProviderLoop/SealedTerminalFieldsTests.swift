import CryptoKit
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

#if DEBUG
/// The fields that end a response (the finish reason, the matched stop
/// sequence, the response hash and its signature) as the coordinator receives
/// them from `ProviderLoop.run()`: only inside the sealed usage, on every
/// connection, whatever the coordinator advertises.
@Suite("Sealed terminal fields", .serialized)
struct SealedTerminalFieldsTests {
    @Test("the registration says the provider seals them")
    func registrationAdvertisesSealing() async throws {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let frame = try #require(await fixture.mock.snapshot().registerFrames.first)
        let object = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        #expect(object["terminal_fields_sealed"] as? Int == 1)
        #expect(await fixture.stop(task))
    }

    @Test("they are sealed even when coordinator_features lacks the flag",
          arguments: [nil, [], ["unrelated_feature"], ["terminal_fields_sealed"]] as [[String]?])
    func sealedWhateverTheCoordinatorAdvertises(features: [String]?) async throws {
        let run = try await serve(coordinatorFeatures: features)
        // Decoded from the frame the mock coordinator received: no clear copy.
        #expect(run.complete.stopSequence == nil)
        #expect(run.complete.responseHash == nil)
        #expect(run.complete.seSignature == nil)

        #expect(run.opened["stop_sequence"] as? String == "a")
        #expect(run.opened["finish_reason"] as? String == "stop")
        let hash = try #require(run.opened["response_hash"] as? String)
        #expect(hash.count == 64)
        let signature = try #require((run.opened["se_signature"] as? String).flatMap { Data(base64Encoded: $0) })
        let publicKey = try P256.Signing.PublicKey(
            rawRepresentation: #require(Data(base64Encoded: run.signerPublicKey)))
        #expect(publicKey.isValidSignature(
            try P256.Signing.ECDSASignature(derRepresentation: signature), for: Data(hash.utf8)))
        #expect(run.opened["chunk_count"] as? Int == run.chunkCount)
        let usage = try #require(run.opened["usage"] as? [String: Any])
        #expect(usage["completion_tokens"] as? Int == Int(run.complete.usage.completionTokens))
        // The clear profile names the stop string's finish only as `stop`.
        #expect(run.complete.profile?.engine?.finishReason == .stop)
    }

    @Test("a usage that cannot be sealed fails the request, never sending clear copies")
    func unsealableUsageFailsTheRequest() async throws {
        let fixture = try await ServeLoopFixture.make()
        await fixture.loop.setUsageSealFailsForTesting(true)
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let requestId = "terminal-fields-unsealed-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: requestId, body: Self.stoppingRequest())
        try await fixture.awaitSubmissions(1)
        Self.finishWithStop(fixture.engine.continuations[0])
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: requestId) > 0
        }
        let snapshot = try #require(done)
        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: requestId) == 1)
        #expect(!snapshot.inferenceComplete.contains { $0.requestId == requestId })
        let error = try #require(snapshot.inferenceErrors.first { $0.requestId == requestId })
        #expect(error.failureCode == .encryptionFailure)
        #expect(error.statusCode == 502)
        #expect(await fixture.stop(task))
    }

    @Test("a request whose usage cannot be sealed is not counted as served or in the local usage history")
    func unsealableUsageIsNotCounted() async throws {
        let fixture = try await ServeLoopFixture.make()
        await fixture.loop.setUsageSealFailsForTesting(true)
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let failed = "terminal-fields-uncounted-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: failed, body: Self.stoppingRequest())
        try await fixture.awaitSubmissions(1)
        Self.finishWithStop(fixture.engine.continuations[0])
        let refused = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceErrors.contains { $0.requestId == failed }
        }
        #expect(refused != nil)
        let stats = await fixture.loop.stats
        #expect(stats.requestsServed == 0)
        #expect(stats.tokensGenerated == 0)
        #expect(stats.promptTokensProcessed == 0)

        // The next request seals and is counted. The history journal writes
        // in order, so once its record is there, a record of the failed
        // request would be there too.
        await fixture.loop.setUsageSealFailsForTesting(false)
        let served = "terminal-fields-counted-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: served, body: Self.stoppingRequest())
        try await fixture.awaitSubmissions(2)
        Self.finishWithStop(fixture.engine.continuations[1])
        let completed = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceComplete.contains { $0.requestId == served }
        }
        #expect(completed != nil)
        #expect(await fixture.loop.stats.requestsServed == 1)
        // The journal stores a keyed digest of each request ID; its key exists
        // once the first record is written.
        var recorded: [String] = []
        var servedDigest: String?
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            recorded = ProviderUsageHistory.read(url: fixture.usageHistoryFile).map(\.id)
            servedDigest = ProviderUsageHistory.requestDigester(historyURL: fixture.usageHistoryFile)?(served)
            if let servedDigest, recorded.contains(servedDigest) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let expected = try #require(servedDigest)
        #expect(recorded == [expected])
        #expect(await fixture.stop(task))
    }

    @Test("a response the coordinator cancels mid-stream is sealed as cancelled, with no clear copies")
    func midStreamCancelIsSealedAsCancelled() async throws {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let consumer = NodeKeyPair.generate()
        let requestId = "terminal-fields-cancelled-\(UUID().uuidString)"
        let body = try JSONSerialization.data(withJSONObject: [
            "model": ServeLoopFixture.modelId,
            "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 4, "stream": true, "reasoning_parser": "none",
        ])
        try await fixture.pushChatRequest(requestId: requestId, consumer: consumer, body: body)
        try await fixture.awaitSubmissions(1)
        fixture.engine.continuations[0].yield(.delta(text: "a", tokens: [5], logprobs: nil))
        // Cancelled only once part of the response has reached the coordinator.
        let streamed = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceChunks.contains { $0.requestId == requestId }
        }
        #expect(streamed != nil)
        try await fixture.mock.pushCancel(requestId: requestId)
        try await fixture.awaitEngineCancellations(1)

        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(15)) {
            ServeLoopFixture.terminalCount($0, requestId: requestId) > 0
        }
        let snapshot = try #require(done)
        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: requestId) == 1)
        let complete = try #require(snapshot.inferenceComplete.first { $0.requestId == requestId })
        #expect(complete.stopSequence == nil)
        #expect(complete.responseHash == nil)
        #expect(complete.seSignature == nil)
        let sealed = try #require(complete.encryptedUsage)
        let opened = try #require(
            try JSONSerialization.jsonObject(with: consumer.decryptPayload(sealed)) as? [String: Any])
        #expect(opened["finish_reason"] as? String == "cancelled")
        #expect(opened["stop_sequence"] == nil)
        #expect((opened["response_hash"] as? String)?.count == 64)
        #expect(await fixture.stop(task))
    }

    @Test("a stop string longer than 4096 UTF-8 bytes is refused with 400 before acceptance",
          arguments: [String(repeating: "x", count: 4097), String(repeating: "é", count: 2049)])
    func overlongStopStringIsRefused(stop: String) async throws {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let requestId = "terminal-fields-long-stop-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: requestId, body: Self.request(stop: ["a", stop]))
        let refused = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceErrors.contains { $0.requestId == requestId }
        }
        let error = refused?.inferenceErrors.first { $0.requestId == requestId }
        #expect(error?.statusCode == 400)
        #expect(error?.failureCode == .invalidRequest)
        #expect(fixture.engine.continuations.isEmpty)
        // Had it been accepted, end its engine stream so the loop stops cleanly.
        if !fixture.engine.continuations.isEmpty { fixture.completeSubmission(0) }
        #expect(await fixture.stop(task))
    }

    @Test("a stop string of exactly 4096 UTF-8 bytes is accepted and served")
    func longestStopStringIsAccepted() async throws {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        let requestId = "terminal-fields-longest-stop-\(UUID().uuidString)"
        let stop = String(repeating: "x", count: 4096)
        try await fixture.pushChatRequest(requestId: requestId, body: Self.request(stop: [stop]))
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let served = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceComplete.contains { $0.requestId == requestId }
        }
        #expect(served != nil)
        #expect(await fixture.stop(task))
    }

    static func request(stop: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": ServeLoopFixture.modelId,
            "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 4, "stream": true, "reasoning_parser": "none", "stop": stop,
        ])
    }

    struct Run {
        var complete: ProviderMessage.InferenceComplete
        var opened: [String: Any]
        var chunkCount: Int
        var signerPublicKey: String
    }

    /// A request whose stop sequence ends it: the fixture's tokenizer decodes
    /// every token as "a".
    static func stoppingRequest() throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": ServeLoopFixture.modelId,
            "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 4, "stream": true, "reasoning_parser": "none", "stop": ["a"],
        ])
    }

    static func finishWithStop(_ continuation: AsyncStream<CBv2Event>.Continuation) {
        continuation.yield(.delta(text: "a", tokens: [5], logprobs: nil))
        continuation.yield(.finished(reason: .stop, usage: .init(promptTokens: 3, completionTokens: 1)))
        continuation.finish()
    }

    /// Serves one stopping request after a trust status with `coordinatorFeatures`.
    func serve(coordinatorFeatures: [String]?) async throws -> Run {
        let fixture = try await ServeLoopFixture.make()
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        try await fixture.mock.pushTrustStatus(.init(
            trustLevel: "hardware", status: "normal", coordinatorFeatures: coordinatorFeatures))

        let consumer = NodeKeyPair.generate()
        let requestId = "terminal-fields-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: requestId, consumer: consumer, body: Self.stoppingRequest())
        try await fixture.awaitSubmissions(1)
        Self.finishWithStop(fixture.engine.continuations[0])

        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceComplete.contains { $0.requestId == requestId }
        }
        let snapshot = try #require(done)
        let complete = try #require(snapshot.inferenceComplete.first { $0.requestId == requestId })
        let sealed = try #require(complete.encryptedUsage)
        let opened = try #require(
            try JSONSerialization.jsonObject(with: consumer.decryptPayload(sealed)) as? [String: Any])
        let chunkCount = snapshot.inferenceChunks.filter { $0.requestId == requestId }.count
        #expect(await fixture.stop(task))
        return Run(complete: complete, opened: opened, chunkCount: chunkCount,
                   signerPublicKey: fixture.signer.publicKeyBase64)
    }
}
#endif
