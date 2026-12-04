import CryptoKit
import Foundation
import Testing

@testable import ProviderCore

#if DEBUG
/// Ordinary requests signed by the coordinator as `ProviderLoop.run()` serves
/// them against a mock coordinator: registered, served with the values they
/// sign, or answered `signature_refused` naming the check that failed.
@Suite("Signed requests in the serve loop", .serialized)
struct SignedRequestServeTests {
    /// A running loop that pins the fixture's signing key, outside any blind posture.
    static func serving(requireSignature: Bool = false) async throws -> (ServeLoopFixture, Task<Void, Error>) {
        let fixture = try await ServeLoopFixture.make()
        await fixture.loop.setRequestSigningForTesting(pins: [BlindRequestFixture.pin], requireSignature: requireSignature)
        let task = fixture.start()
        _ = try await fixture.awaitRegistration()
        return (fixture, task)
    }

    @Test("a provider that pins a key registers request signing, its requirement and its skew", arguments: [false, true])
    func registration(requireSignature: Bool) async throws {
        let (fixture, task) = try await Self.serving(requireSignature: requireSignature)
        let frame = try #require(fixture.mock.snapshot().registerFrames.first)
        let object = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let signing = try #require(object["request_signing"] as? [String: Any])
        let keys = try #require(signing["keys"] as? [[String: Any]])
        #expect(keys.map { $0["kid"] as? String } == [BlindRequestFixture.pin.keyID])
        #expect(signing["require_signature"] as? Bool == (requireSignature ? true : nil))
        #expect(signing["clock_skew_ms"] == nil)
        #expect(await fixture.stop(task))
    }

    @Test("a request whose signature verifies is served")
    func served() async throws {
        let (fixture, task) = try await Self.serving(requireSignature: true)
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let request = SignedRequestFixture(reservationID: nil)
        try await fixture.mock.pushInferenceRequest(try request.frame(recipient: recipient))
        try await fixture.awaitSubmissions(1)
        fixture.completeSubmission(0)
        let requestID = request.requestID
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: requestID) > 0
        }
        #expect(await fixture.stop(task))
        let snapshot = try #require(done)
        #expect(snapshot.inferenceComplete.contains { $0.requestId == request.requestID })
        #expect(!snapshot.inferenceErrors.contains { $0.requestId == request.requestID })
    }

    /// Each refusal is answered once, as `signature_refused` with its reason,
    /// and nothing reaches the engine.
    @Test("a request whose signature is refused is answered signature_refused with the coordinator's reason")
    func refusals() async throws {
        let (fixture, task) = try await Self.serving(requireSignature: true)
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let cases: [(InferenceErrorReason, CoordinatorMessage.InferenceRequest)] = [
            (.signatureMissing, try SignedRequestFixture(reservationID: nil).frame(recipient: recipient, signed: false)),
            (.signatureUnknownKey, try SignedRequestFixture(reservationID: nil, signingKey: .init())
                .frame(recipient: recipient)),
            (.signatureWrongRecipient, try SignedRequestFixture(reservationID: nil)
                .frame(recipient: recipient, signedFor: NodeKeyPair.generate().publicKeyBytes)),
            (.signatureModelMismatch, try SignedRequestFixture(reservationID: nil, bodyModel: "another-model")
                .frame(recipient: recipient)),
        ]
        for (_, frame) in cases { try await fixture.mock.pushInferenceRequest(frame) }
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) { snapshot in
            cases.allSatisfy { ServeLoopFixture.terminalCount(snapshot, requestId: $0.1.requestId) > 0 }
        }
        let submissions = fixture.engine.ordinarySubmissionCount
        #expect(await fixture.stop(task))
        let snapshot = try #require(done)
        for (reason, frame) in cases {
            let errors = snapshot.inferenceErrors.filter { $0.requestId == frame.requestId }
            #expect(errors.count == 1, "\(reason)")
            #expect(errors.first?.failureCode == .signatureRefused, "\(reason)")
            #expect(errors.first?.errorReason == reason, "\(reason)")
            #expect(errors.first?.statusCode == 502, "\(reason)")
            #expect(!snapshot.inferenceComplete.contains { $0.requestId == frame.requestId }, "\(reason)")
        }
        #expect(submissions == 0)
    }

    /// A build that requires signatures registers again, through the drained
    /// planned reconnect, once its measured skew crosses the coordinator's
    /// stop, and registers the skew it measured. The drain begins before the
    /// request that measured it is admitted, so that request is answered as
    /// any arriving during a planned reconnect: `draining`, health-neutral,
    /// served elsewhere.
    @Test("a skew past the coordinator's stop registers again with the measured skew")
    func skewReregisters() async throws {
        let (fixture, task) = try await Self.serving(requireSignature: true)
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let request = SignedRequestFixture(
            reservationID: nil, issuedAtMs: Int64(Date().timeIntervalSince1970 * 1000) - 280_000)
        try await fixture.mock.pushInferenceRequest(try request.frame(recipient: recipient))
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(30)) { $0.registerFrames.count >= 2 }
        let submissions = fixture.engine.ordinarySubmissionCount
        #expect(await fixture.stop(task))
        let snapshot = try #require(done)
        let object = try #require(try JSONSerialization.jsonObject(with: snapshot.registerFrames[1]) as? [String: Any])
        let signing = try #require(object["request_signing"] as? [String: Any])
        let skew = try #require(signing["clock_skew_ms"] as? Int)
        #expect(skew >= Int(RequestSigningClockSkew.stopMs))
        #expect(signing["require_signature"] as? Bool == true)
        #expect(submissions == 0)
        #expect(snapshot.inferenceErrors.filter { $0.requestId == request.requestID }
            .allSatisfy { $0.errorReason == .draining })
    }

    /// The copy being served is the only one answered: a second copy, or the
    /// same request id signed again, is ignored while the first is live.
    @Test("a repeat of a request being served gets no answer")
    func repeatGetsNoAnswer() async throws {
        let (fixture, task) = try await Self.serving()
        let recipient = await fixture.loop.keyPair.publicKeyBytes
        let request = SignedRequestFixture(reservationID: nil)
        let first = try request.frame(recipient: recipient)
        try await fixture.mock.pushInferenceRequest(first)
        try await fixture.awaitSubmissions(1)
        try await fixture.mock.pushInferenceRequest(first)
        try await fixture.mock.pushInferenceRequest(try request.frame(recipient: recipient))
        fixture.completeSubmission(0)
        let requestID = request.requestID
        let done = try await fixture.mock.waitForSnapshot(timeout: .seconds(10)) {
            ServeLoopFixture.terminalCount($0, requestId: requestID) > 0
        }
        let submissions = fixture.engine.ordinarySubmissionCount
        #expect(await fixture.stop(task))
        let snapshot = try #require(done)
        #expect(ServeLoopFixture.terminalCount(snapshot, requestId: request.requestID) == 1)
        #expect(snapshot.inferenceComplete.contains { $0.requestId == request.requestID })
        #expect(submissions == 1)
    }
}
#endif
