import CryptoKit
import Foundation
import Testing

@testable import ProviderCore

/// What a build does with an ordinary request's `signed_request`
/// (`CoordinatorRequestVerifier`): the shared vectors decoded as the provider
/// receives them, the served-once set, the clock skew it registers, and the
/// failure it answers.
@Suite("Coordinator request verifier")
struct CoordinatorRequestVerifierTests {
    typealias Vectors = CoordinatorRequestJWSVectorTests.Vectors

    /// Each frame vector, decoded as an `inference_request`, checked by the
    /// vectors' verifier with a fresh served set.
    private func check(_ vectors: Vectors, _ frame: CoordinatorMessage.InferenceRequest,
                       requireSignature: Bool) throws -> CoordinatorRequestVerifier.Outcome {
        let body = try #require(frame.encryptedBody)
        var served = CoordinatorServedRequests()
        var skew = RequestSigningClockSkew()
        return CoordinatorRequestVerifier(pins: vectors.pins, requireSignature: requireSignature).check(
            frame.signedRequest, requestID: frame.requestId, serviceReservationID: frame.serviceReservationID,
            recipientPublicKey: vectors.recipient,
            senderPublicKey: try #require(Data(base64Encoded: body.ephemeralPublicKey)),
            ciphertext: try #require(Data(base64Encoded: body.ciphertext)),
            now: vectors.now, served: &served, skew: &skew)
    }

    private func decode(_ vector: [String: Any]) throws -> CoordinatorMessage.InferenceRequest {
        let object = try #require(vector["frame"] as? [String: Any])
        let message = try ProviderProtocolCodec.decodeCoordinatorMessage(
            from: JSONSerialization.data(withJSONObject: object))
        guard case .inferenceRequest(let frame) = message else {
            Issue.record("\(vector["name"] ?? "?") is not an inference_request")
            throw CancellationError()
        }
        return frame
    }

    /// The vectors' verifier requires a signature: every frame is served or
    /// refused exactly as the vector says, the v1-only frame as
    /// `missing_signature`, and a served one carries the payload's values,
    /// which for these frames are the clear copies.
    @Test("every frame vector, decoded as an ordinary request, is served or refused as stated")
    func frameVectorsThroughDecode() throws {
        let vectors = try Vectors()
        #expect(vectors.root["verifier"].flatMap { $0 as? [String: Any] }?["require_signature"] as? Bool == true)
        for vector in vectors.frames {
            let name = try #require(vector["name"] as? String)
            let expect = try #require(vector["expect"] as? [String: Any])
            let frame = try decode(vector)
            switch try check(vectors, frame, requireSignature: true) {
            case .verified(let verified):
                #expect(expect["result"] as? String == "serve", "\(name) served")
                #expect(frame.signed(by: verified.payload) == frame, "\(name)")
            case .refused(let refusal):
                #expect(expect["result"] as? String == "refuse", "\(name) refused as \(refusal.rawValue)")
                #expect(refusal.rawValue == expect["reason"] as? String, "\(name) refused as \(refusal.rawValue)")
            case .unsigned, .duplicate:
                Issue.record("\(name) was neither served signed nor refused")
            }
        }
    }

    /// A build that does not require a signature serves an unsigned frame
    /// (here the v1-only one) and checks every signed frame the same way.
    @Test("without the requirement an unsigned frame is served and a signed one is still checked")
    func frameVectorsWithoutRequirement() throws {
        let vectors = try Vectors()
        for vector in vectors.frames {
            let name = try #require(vector["name"] as? String)
            let expect = try #require(vector["expect"] as? [String: Any])
            let outcome = try check(vectors, decode(vector), requireSignature: false)
            switch expect["reason"] as? String {
            case "missing_signature": #expect(outcome == .unsigned, "\(name)")
            case let reason?: #expect(outcome == .refused(try #require(CoordinatorRequestJWS.Refusal(rawValue: reason))), "\(name)")
            case nil:
                guard case .verified = outcome else { Issue.record("\(name): \(outcome)"); continue }
            }
        }
    }

    @Test("a build without a pin serves every request unchecked and registers nothing")
    func withoutAPin() throws {
        let vectors = try Vectors()
        let verifier = CoordinatorRequestVerifier(pins: [], requireSignature: true)
        #expect(!verifier.requireSignature)
        #expect(!verifier.checksRequests)
        #expect(verifier.registration(now: vectors.now, clockSkewMs: 0) == nil)
        for vector in vectors.frames {
            let frame = try decode(vector)
            var served = CoordinatorServedRequests()
            var skew = RequestSigningClockSkew()
            #expect(verifier.check(
                frame.signedRequest, requestID: frame.requestId, serviceReservationID: nil,
                recipientPublicKey: vectors.recipient, senderPublicKey: Data(count: 32), ciphertext: Data(),
                now: vectors.now, served: &served, skew: &skew) == .unsigned)
        }
    }

    /// No build pins a key or requires a signature yet; production checks a
    /// signature only when one is present until its coordinators sign apart
    /// from the combined process.
    @Test("every environment ships with no pin and no requirement", arguments: BuildEnvironment.allCases)
    func shippedPolicy(environment: BuildEnvironment) {
        let verifier = CoordinatorRequestVerifier.pinned(for: environment)
        #expect(verifier.pins.isEmpty)
        #expect(!verifier.requireSignature)
        #expect(verifier.registration(now: Date(), clockSkewMs: 0) == nil)
    }

    @Test("a signature over blind terms does not serve an ordinary request")
    func blindPayloadOnAnOrdinaryFrame() throws {
        let provider = NodeKeyPair.generate()
        let fixture = SignedRequestFixture(payloadFields: ["blind": ["v": 1]])
        let frame = try fixture.frame(recipient: provider.publicKeyBytes)
        #expect(try outcome(of: frame, for: provider) == .refused(.badPayload))
    }

    @Test("a signature for another provider is refused")
    func anotherRecipient() throws {
        let provider = NodeKeyPair.generate()
        let frame = try SignedRequestFixture().frame(
            recipient: provider.publicKeyBytes, signedFor: NodeKeyPair.generate().publicKeyBytes)
        #expect(try outcome(of: frame, for: provider) == .refused(.wrongRecipient))
        // A provider with no sealing key of its own is no recipient either.
        #expect(try outcome(of: frame, for: provider, recipient: .some(nil)) == .refused(.wrongRecipient))
    }

    /// The same signed bytes, or the same request id signed again, are a
    /// duplicate until the first signature's window ends.
    @Test("a request is served once in its window, by signed bytes and by request id")
    func servedOnce() throws {
        let provider = NodeKeyPair.generate()
        var served = CoordinatorServedRequests()
        var skew = RequestSigningClockSkew()
        let fixture = SignedRequestFixture()
        let first = try fixture.frame(recipient: provider.publicKeyBytes)
        let resigned = try fixture.frame(recipient: provider.publicKeyBytes)
        #expect(first.signedRequest != resigned.signedRequest)
        guard case .verified = try outcome(of: first, for: provider, served: &served, skew: &skew) else {
            Issue.record("the first copy was not served"); return
        }
        #expect(try outcome(of: first, for: provider, served: &served, skew: &skew) == .duplicate)
        #expect(try outcome(of: resigned, for: provider, served: &served, skew: &skew) == .duplicate)
        let afterWindow = Date(timeIntervalSince1970: Double(fixture.issuedAtMs + CoordinatorRequestJWS.freshnessMs) / 1000 + 1)
        #expect(try outcome(of: first, for: provider, now: afterWindow, served: &served, skew: &skew)
            == .refused(.stale))
    }

    /// A full set refuses a new request rather than forget one still in its
    /// window, and makes room once entries expire.
    @Test("a full served set refuses replay_set_full and never evicts a live entry")
    func fullServedSet() throws {
        let provider = NodeKeyPair.generate()
        var served = CoordinatorServedRequests(capacity: 2)
        var skew = RequestSigningClockSkew()
        let first = try SignedRequestFixture().frame(recipient: provider.publicKeyBytes)
        guard case .verified = try outcome(of: first, for: provider, served: &served, skew: &skew) else {
            Issue.record("the first request was not served"); return
        }
        let second = try SignedRequestFixture().frame(recipient: provider.publicKeyBytes)
        #expect(try outcome(of: second, for: provider, served: &served, skew: &skew) == .refused(.replaySetFull))
        #expect(try outcome(of: first, for: provider, served: &served, skew: &skew) == .duplicate)

        let later = Date().addingTimeInterval(TimeInterval(CoordinatorRequestJWS.freshnessMs) / 1000 + 5)
        let third = try SignedRequestFixture(issuedAtMs: Int64(later.timeIntervalSince1970 * 1000))
            .frame(recipient: provider.publicKeyBytes)
        guard case .verified = try outcome(of: third, for: provider, now: later, served: &served, skew: &skew) else {
            Issue.record("an expired entry did not make room"); return
        }
    }

    /// Skew is measured from every signature that verified, fresh or not.
    @Test("clock skew is measured from each verified signature and asks to register again once per crossing")
    func clockSkew() throws {
        let provider = NodeKeyPair.generate()
        var served = CoordinatorServedRequests()
        var skew = RequestSigningClockSkew()
        let now = Date()
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        _ = try outcome(of: SignedRequestFixture(issuedAtMs: nowMs - 1_500).frame(recipient: provider.publicKeyBytes),
                        for: provider, now: now, served: &served, skew: &skew)
        #expect(skew.latestMs == 1_500)
        let asked1 = skew.takeReregistration()
        #expect(!asked1)

        let stale = try SignedRequestFixture(issuedAtMs: nowMs - 310_000).frame(recipient: provider.publicKeyBytes)
        #expect(try outcome(of: stale, for: provider, now: now, served: &served, skew: &skew) == .refused(.stale))
        #expect(skew.latestMs == 310_000)
        #expect(skew.crossedStopSinceRegistration)
        let asked2 = skew.takeReregistration()
        #expect(asked2)
        let asked3 = skew.takeReregistration()
        #expect(!asked3)
        skew.noteRegistered()
        #expect(skew.registeredMs == 310_000)
        let asked4 = skew.takeReregistration()
        #expect(!asked4)

        let unknownKey = try SignedRequestFixture(issuedAtMs: nowMs, signingKey: .init())
            .frame(recipient: provider.publicKeyBytes)
        #expect(try outcome(of: unknownKey, for: provider, now: now, served: &served, skew: &skew)
            == .refused(.unknownKey))
        #expect(skew.latestMs == 310_000)

        let ahead = try SignedRequestFixture(issuedAtMs: nowMs + 2_000).frame(recipient: provider.publicKeyBytes)
        _ = try outcome(of: ahead, for: provider, now: now, served: &served, skew: &skew)
        #expect(skew.latestMs == -2_000)
        let asked5 = skew.takeReregistration()
        #expect(asked5)
        #expect(RequestSigningClockSkew.atStop(-270_000))
        #expect(!RequestSigningClockSkew.atStop(269_999))
    }

    @Test("registration lists live pins, and a requiring build registers with every pin expired")
    func registration() throws {
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let key = BlindRequestFixture.signingKey.publicKey
        let live = CoordinatorRequestSigningPin(publicKey: key, expiresAtMs: nowMs + 60_000)
        let expired = CoordinatorRequestSigningPin(publicKey: Curve25519.Signing.PrivateKey().publicKey,
                                                   expiresAtMs: nowMs - 1)
        let checking = CoordinatorRequestVerifier(pins: [live, expired], requireSignature: false)
        #expect(checking.registration(now: now, clockSkewMs: 12) == ProviderRequestSigning(
            keys: [.init(keyID: live.keyID, expiresAtMs: live.expiresAtMs)], clockSkewMs: 12))
        #expect(CoordinatorRequestVerifier(pins: [expired], requireSignature: false)
            .registration(now: now, clockSkewMs: 0) == nil)
        #expect(CoordinatorRequestVerifier(pins: [expired], requireSignature: true)
            .registration(now: now, clockSkewMs: -5) == ProviderRequestSigning(
                keys: [], requireSignature: true, clockSkewMs: -5))
    }

    @Test("request_signing omits require_signature and clock_skew_ms when false and 0")
    func registrationEncoding() throws {
        let pin = ProviderRequestSigning.Pin(keyID: "kid", expiresAtMs: 7)
        let plain = try JSONEncoder().encode(ProviderRequestSigning(keys: [pin]))
        #expect(try JSONSerialization.jsonObject(with: plain) as? NSDictionary
            == ["keys": [["kid": "kid", "expires_at_ms": 7]]] as NSDictionary)
        let full = ProviderRequestSigning(keys: [], requireSignature: true, clockSkewMs: -270_000)
        let encoded = try JSONEncoder().encode(full)
        #expect(try JSONSerialization.jsonObject(with: encoded) as? NSDictionary
            == ["keys": [], "require_signature": true, "clock_skew_ms": -270_000] as NSDictionary)
        #expect(try JSONDecoder().decode(ProviderRequestSigning.self, from: encoded) == full)
        #expect(try JSONDecoder().decode(ProviderRequestSigning.self, from: Data("{}".utf8))
            == ProviderRequestSigning(keys: []))
    }

    /// The reasons are the coordinator's (`protocol.InferenceErrorReasonsSignature`).
    @Test("every refusal answers signature_refused with its own reason")
    func refusalReasons() {
        let coordinatorReasons: Set<String> = [
            "missing_signature", "malformed_jws", "unknown_key", "expired_key", "bad_signature", "stale",
            "future", "wrong_recipient", "wrong_body", "bad_payload", "model_mismatch", "replay_set_full",
        ]
        #expect(Set(CoordinatorRequestJWS.Refusal.allCases.map(\.rawValue)) == coordinatorReasons)
        for refusal in CoordinatorRequestJWS.Refusal.allCases {
            let failure = InferenceFailure.signatureRefused(refusal)
            #expect(failure.code == .signatureRefused)
            #expect(failure.statusCode == 502)
            #expect(failure.errorReason?.rawValue == refusal.rawValue)
            #expect(!failure.code.dependsOnRequestContent)
        }
    }

    /// The projection takes every value a provider acts on from the payload,
    /// an absent one included, and drops what no signature covers.
    @Test("a verified request is served with the signed values, never the clear copies")
    func servedWithSignedValues() throws {
        let provider = NodeKeyPair.generate()
        var fixture = SignedRequestFixture(cacheScope: "signed-scope")
        fixture.payloadFields = ["first_content_budget_ms": 9_000, "tool_schema_metadata_protocol": 1]
        var frame = try fixture.frame(recipient: provider.publicKeyBytes, clearCacheScope: "clear-scope")
        frame.firstContentBudgetMs = 1
        frame.prefixCacheProtocol = 4
        frame.answerPrefill = true
        guard case .verified(let verified) = try outcome(of: frame, for: provider) else {
            Issue.record("not served"); return
        }
        let request = frame.signed(by: verified.payload)
        #expect(request.cacheScope == "signed-scope")
        #expect(request.firstContentBudgetMs == 9_000)
        #expect(request.toolSchemaMetadataProtocol == 1)
        #expect(request.prefixCacheProtocol == nil)
        #expect(!request.answerPrefill)
        #expect(request.serviceReservationID == fixture.reservationID)
        #expect(request.encryptedBody == frame.encryptedBody)
        #expect(request.signedRequest == frame.signedRequest)
    }

    /// The fixture-pin verifier's outcome for `frame` received by `provider`.
    /// `recipient` replaces the provider's own key, `.some(nil)` for none: a
    /// bare `nil` is the default.
    private func outcome(of frame: CoordinatorMessage.InferenceRequest, for provider: NodeKeyPair,
                         recipient: Data?? = .none, now: Date = Date()) throws -> CoordinatorRequestVerifier.Outcome {
        var served = CoordinatorServedRequests()
        var skew = RequestSigningClockSkew()
        return try outcome(of: frame, for: provider, recipient: recipient, now: now, served: &served, skew: &skew)
    }

    private func outcome(of frame: CoordinatorMessage.InferenceRequest, for provider: NodeKeyPair,
                         recipient: Data?? = .none, now: Date = Date(),
                         served: inout CoordinatorServedRequests,
                         skew: inout RequestSigningClockSkew) throws -> CoordinatorRequestVerifier.Outcome {
        let body = try #require(frame.encryptedBody)
        return CoordinatorRequestVerifier(pins: [BlindRequestFixture.pin], requireSignature: false).check(
            frame.signedRequest, requestID: frame.requestId, serviceReservationID: frame.serviceReservationID,
            recipientPublicKey: recipient ?? provider.publicKeyBytes,
            senderPublicKey: try #require(Data(base64Encoded: body.ephemeralPublicKey)),
            ciphertext: try #require(Data(base64Encoded: body.ciphertext)),
            now: now, served: &served, skew: &skew)
    }
}
