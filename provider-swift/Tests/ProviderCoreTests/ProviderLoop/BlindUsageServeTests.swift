import CryptoKit
import Foundation
import Testing

@testable import ProviderCore

#if DEBUG
/// A served blind request's completion as the coordinator receives it from
/// `ProviderLoop.run()`: beside the clear usage and the sealed usage, a usage
/// statement this Mac signs over the request's terms, the usage, and digests of
/// the frames and the sealed usage it sent. A usage it cannot seal ends the
/// request with `encryption_failure` instead.
@Suite("Blind usage in the serve loop", .serialized)
struct BlindUsageServeTests {
    /// The field names of a usage statement, in signed order.
    static let fields = [
        "request_id", "signed_request_sha256", "recipient_public_key", "client_public_key", "client_nonce",
        "model", "max_tokens", "prompt_tokens", "completion_tokens", "reasoning_tokens", "cached_tokens",
        "finish_reason", "chunk_count", "frames_sha256", "sealed_usage_sha256", "issued_at_ms",
    ]

    /// `data` as a JSON object.
    static func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// The completion frame of `requestID` in `snapshot`, as sent.
    static func completeFrame(_ snapshot: CapturedMessages, _ requestID: String) throws -> [String: Any] {
        let frames = try snapshot.inferenceCompleteFrames.map(object)
        return try #require(frames.first { $0["request_id"] as? String == requestID })
    }

    @Test("a served blind request's completion carries its usage, signed over its terms, frames and sealed usage")
    func signedUsage() async throws {
        let (fixture, task) = try await BlindRequestServeTests.serving()
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let request = BlindRequestFixture()
        let requestID = request.requestID
        let frame = try request.frame(recipient: recipient)
        try await fixture.mock.pushInferenceRequest(frame)
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: requestID) > 0
        }
        let snapshot = try #require(done)
        #expect(await fixture.stop(task))

        let complete = try Self.completeFrame(snapshot, requestID)
        let signed = try #require(complete["blind_usage"] as? [String: Any])
        let statement = try #require(signed["statement"] as? [String: Any])
        #expect(Set(statement.keys) == Set(Self.fields))
        let jws = try #require(frame.blind?.signedRequest)
        #expect(statement["request_id"] as? String == requestID)
        #expect(statement["signed_request_sha256"] as? String == BlindRequestFixture.digest(of: jws))
        #expect(statement["recipient_public_key"] as? String == recipient.base64EncodedString())
        #expect(statement["client_public_key"] as? String == request.client.publicKeyBytes.base64EncodedString())
        #expect(statement["client_nonce"] as? String == request.nonce)
        #expect(statement["model"] as? String == request.model)
        #expect(statement["max_tokens"] as? Int == request.maxTokens)
        #expect(statement["finish_reason"] as? String == "length")

        // The scripted engine's terminal supplies both billable totals.
        #expect(statement["prompt_tokens"] as? Int == 3)
        #expect(statement["completion_tokens"] as? Int == 1)
        // The numbers are the clear usage's.
        let usage = try #require(complete["usage"] as? [String: Any])
        #expect(statement["prompt_tokens"] as? Int == usage["prompt_tokens"] as? Int)
        #expect(statement["completion_tokens"] as? Int == usage["completion_tokens"] as? Int)
        #expect(statement["reasoning_tokens"] as? Int == (usage["reasoning_tokens"] as? Int ?? 0))
        #expect(statement["cached_tokens"] as? Int == (usage["cached_tokens"] as? Int ?? 0))

        // The digests are of the frames and the sealed usage as sent.
        let chunks = snapshot.inferenceChunks.filter { $0.requestId == requestID }
        #expect(statement["chunk_count"] as? Int == chunks.count)
        var framesDigest = SHA256()
        for chunk in chunks {
            let payload = try #require(chunk.encryptedData)
            framesDigest.update(data: try #require(Data(base64Encoded: payload.ciphertext)))
        }
        #expect(statement["frames_sha256"] as? String == Data(framesDigest.finalize()).base64EncodedString())
        let sealed = try #require(complete["encrypted_usage"] as? [String: Any])
        let sealedText = try #require(sealed["ciphertext"] as? String)
        let sealedBytes = try #require(Data(base64Encoded: sealedText))
        #expect(statement["sealed_usage_sha256"] as? String
            == Data(SHA256.hash(data: sealedBytes)).base64EncodedString())
        let sender = try #require(sealed["ephemeral_public_key"] as? String)
        let opened = try Self.object(request.client.decryptPayload(
            EncryptedPayload(ephemeralPublicKey: sender, ciphertext: sealedText)))
        #expect(opened["chunk_count"] as? Int == chunks.count)

        // The signature covers the domain, then each field's string form, in order.
        var bytes = Data()
        func append(_ text: String) {
            withUnsafeBytes(of: UInt32(text.utf8.count).bigEndian) { bytes.append(contentsOf: $0) }
            bytes.append(Data(text.utf8))
        }
        append("darkbloom-blind-usage-v1")
        for field in Self.fields {
            let value = try #require(statement[field])
            if let text = value as? String {
                append(text)
            } else {
                let number = try #require(value as? Int)
                append(String(number))
            }
        }
        let key = try P256.Signing.PublicKey(
            rawRepresentation: #require(Data(base64Encoded: fixture.signer.publicKeyBase64)))
        let signatureText = try #require(signed["signature"] as? String)
        let signature = try P256.Signing.ECDSASignature(
            derRepresentation: #require(Data(base64Encoded: signatureText)))
        #expect(key.isValidSignature(signature, for: bytes))
    }

    @Test("a blind request whose usage cannot be sealed ends with encryption_failure, never a completion or a refusal")
    func unsealableUsage() async throws {
        let (fixture, task) = try await BlindRequestServeTests.serving()
        await fixture.loop.setUsageSealFailsForTesting(true)
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let request = BlindRequestFixture()
        let requestID = request.requestID
        try await fixture.mock.pushInferenceRequest(try request.frame(recipient: recipient))
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: requestID) > 0
        }
        let snapshot = try #require(done)
        #expect(await fixture.stop(task))
        #expect(!snapshot.inferenceComplete.contains { $0.requestId == requestID })
        let error = try #require(snapshot.inferenceErrors.first { $0.requestId == requestID })
        #expect(error.failureCode == .encryptionFailure)
        #expect(error.statusCode == 502)
        #expect(error.blindRefusal == nil)
    }

    @Test("missing engine counts after a delivered token", arguments: [true, false])
    func missingEngineCounts(blind: Bool) async throws {
        let (fixture, task) = try await BlindRequestServeTests.serving()
        let request = BlindRequestFixture()
        let id = request.requestID
        if blind {
            let recipient = await fixture.loop.keyPair.publicKeyBytes
            try await fixture.mock.pushInferenceRequest(try request.frame(recipient: recipient))
        } else {
            try await fixture.pushChatRequest(requestId: id)
        }
        try await fixture.awaitSubmissions(1)
        let stream = fixture.engine.continuations[0]
        stream.yield(.delta(text: "a", tokens: [5], logprobs: nil))
        stream.yield(.finished(reason: .length, usage: .init(promptTokens: 0, completionTokens: 0)))
        stream.finish()
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: id) > 0
        }
        let snapshot = try #require(done)
        #expect(await fixture.stop(task))
        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: id) == 1)
        if blind {
            let error = try #require(snapshot.inferenceErrors.first { $0.requestId == id })
            #expect(error.failureCode == .internalFailure)
            #expect(error.statusCode == 502)
            let errors = try snapshot.inferenceErrorFrames.map(Self.object)
            let wire = try #require(errors.first { $0["request_id"] as? String == id })
            for key in ["blind_usage", "usage", "encrypted_usage", "blind_refusal", "profile"] {
                #expect(wire[key] == nil)
            }
        } else {
            let complete = try Self.completeFrame(snapshot, id)
            let usage = try #require(complete["usage"] as? [String: Any])
            #expect(usage["prompt_tokens"] as? Int == 3)
            #expect(usage["completion_tokens"] as? Int == 1)
            #expect(complete["encrypted_usage"] != nil)
            #expect(complete["blind_usage"] == nil)
        }
    }

    @Test("a blind mid-stream cancel without measurable counts ends health-neutral and nonbillable")
    func midStreamCancelWithoutMeasuredCounts() async throws {
        let (fixture, task) = try await BlindRequestServeTests.serving()
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let request = BlindRequestFixture()
        let id = request.requestID
        try await fixture.mock.pushInferenceRequest(try request.frame(recipient: recipient))
        try await fixture.awaitSubmissions(1)

        // Deliver one encrypted token on the wire before cancelling. Wait for the frame that carries it:
        // the stream's opening frame has no content, and a cancel after it alone ends as a refund.
        fixture.engine.continuations[0].yield(.delta(text: "a", tokens: [5], logprobs: nil))
        let client = request.client
        let streamed = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            $0.inferenceChunks.contains { chunk in
                guard chunk.requestId == id, let sealed = chunk.encryptedData,
                      let opened = try? client.decryptPayload(sealed) else { return false }
                return ProviderLoop.parseStreamChunk(String(decoding: opened, as: UTF8.self))?.contentDelta == "a"
            }
        }
        #expect(streamed != nil)

        try await fixture.mock.pushCancel(requestId: id)
        try await fixture.awaitEngineCancellations(1)
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: id) > 0
        }
        let snapshot = try #require(done)
        #expect(await fixture.stop(task))

        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: id) == 1)
        #expect(!snapshot.inferenceComplete.contains { $0.requestId == id })
        let error = try #require(snapshot.inferenceErrors.first { $0.requestId == id })
        #expect(error.failureCode == .cancelled)
        #expect(error.statusCode == 499)
        #expect(error.terminalCause == .cancelled)
        let errors = try snapshot.inferenceErrorFrames.map(Self.object)
        let wire = try #require(errors.first { $0["request_id"] as? String == id })
        #expect(wire["terminal_cause"] as? String == "cancelled")
        for key in ["blind_usage", "usage", "encrypted_usage", "blind_refusal", "profile"] {
            #expect(wire[key] == nil)
        }
    }

    @Test("a blind request to a reasoning-capable model or active reasoning parser is refused before generation",
          arguments: [("qwen3_5", [#""reasoning_parser":"none""#]), (nil, [])] as [(String?, [String])])
    func reasoningModelRefusedUpFront(modelType: String?, defaultMembers: [String]) async throws {
        let (fixture, task) = try await BlindRequestServeTests.serving(modelType: modelType)
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        var request = BlindRequestFixture()
        request.defaultMembers = defaultMembers
        let id = request.requestID
        let frame = try request.frame(recipient: recipient)
        try await fixture.mock.pushInferenceRequest(frame)

        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: id) > 0
        }
        let snapshot = try #require(done)
        #expect(await fixture.stop(task))

        #expect(fixture.engine.continuations.isEmpty)
        #expect(snapshot.inferenceChunks.filter { $0.requestId == id }.isEmpty)
        #expect(!snapshot.inferenceComplete.contains { $0.requestId == id })
        let error = try #require(snapshot.inferenceErrors.first { $0.requestId == id })
        #expect(error.failureCode == .blindRefused)
        #expect(error.statusCode == 400)
        let refusal = try #require(error.blindRefusal)
        #expect(refusal.statement["reason"] == .text(BlindRefusalReason.contentUnsupported.rawValue))
        let jws = try #require(frame.blind?.signedRequest)
        #expect(refusal.statement["signed_request_sha256"] == .text(BlindRequestFixture.digest(of: jws)))
        #expect(try BlindRequestFixture.refusalVerifies(refusal, publicKeyBase64: fixture.signer.publicKeyBase64))
        let errors = try snapshot.inferenceErrorFrames.map(Self.object)
        let wire = try #require(errors.first { $0["request_id"] as? String == id })
        #expect(wire["profile"] == nil)
    }

    @Test("an ordinary request's completion carries no blind usage")
    func ordinaryCompletion() async throws {
        let (fixture, task) = try await BlindRequestServeTests.serving()
        let requestID = "ordinary-\(UUID().uuidString)"
        try await fixture.pushChatRequest(requestId: requestID)
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: requestID) > 0
        }
        let snapshot = try #require(done)
        #expect(await fixture.stop(task))
        #expect(try Self.completeFrame(snapshot, requestID)["blind_usage"] == nil)
    }
}
#endif
