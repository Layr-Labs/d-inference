#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import ProviderCore

@Suite("ZTEP v0 Canonical RFC 7515/9864 signed_request JWS & Reconnect Posture Refresh")
struct SovereignRequestJWSTests {
    private func makeJWSRequest(
        id: String,
        plaintext: Data,
        providerKeyPair: NodeKeyPair,
        coordinatorSigningKey: Curve25519.Signing.PrivateKey,
        outerCacheScope: String? = nil,
        signedCacheScope: String? = nil,
        issuedAt: Date = Date(),
        mutatePayload: ((inout SignedInferenceRequest) -> Void)? = nil
    ) throws -> (request: CoordinatorMessage.InferenceRequest, senderPubKey: Data, ciphertext: Data, jws: String) {
        let sender = NodeKeyPair.generate()
        let ciphertext = try sender.encrypt(
            recipientPublicKey: providerKeyPair.publicKeyBytes,
            plaintext: plaintext
        )
        let payloadBody = EncryptedPayload(
            ephemeralPublicKey: sender.publicKeyBase64,
            ciphertext: ciphertext.base64EncodedString()
        )
        let reservation = UUID().uuidString
        let digest = CoordinatorRequestSignature.sealedBodyDigest(
            senderPublicKey: sender.publicKeyBytes,
            ciphertext: ciphertext
        ).base64EncodedString()

        var signedPayload = SignedInferenceRequest(
            issuedAtMs: Int64(issuedAt.timeIntervalSince1970 * 1000),
            requestId: id,
            serviceReservationID: reservation,
            model: "qwen3.5-9b",
            recipientPublicKey: providerKeyPair.publicKeyBase64,
            sealedBodySha256: digest,
            cacheScope: signedCacheScope
        )
        mutatePayload?(&signedPayload)

        let jws = try SovereignRequestJWS.sign(signedPayload, using: coordinatorSigningKey)
        let request = CoordinatorMessage.InferenceRequest(
            requestId: id,
            encryptedBody: payloadBody,
            cacheScope: outerCacheScope,
            serviceReservationID: reservation,
            signedRequest: jws
        )
        return (request, sender.publicKeyBytes, ciphertext, jws)
    }

    @Test func rfc7638JWKThumbprintMatchesExact43CharBase64URLSpec() {
        let rawKey = Data((0..<32).map { UInt8($0) })
        let pub = try! Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
        let kid = SovereignRequestJWS.keyID(of: pub)
        #expect(kid.count == 43)

        // Independent recomputation per RFC 7638.
        let x = rawKey.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let canonicalJWK = #"{"crv":"Ed25519","kty":"OKP","x":"\#(x)"}"#
        let expected = Data(SHA256.hash(data: Data(canonicalJWK.utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(kid == expected)
    }

    @Test func validSignedRequestJWSVerifiesBeforeECDHAndBlocksReplay() throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let gate = try SovereignRequestGate(verifier: verifier, sealedCacheMetadataMode: .only)

        let expectedPlaintext = Data(#"{"model":"qwen3.5-9b","messages":[{"role":"user","content":"jws-secret"}]}"#.utf8)
        let now = Date()
        let built = try makeJWSRequest(
            id: "jws-valid-01",
            plaintext: expectedPlaintext,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            outerCacheScope: nil,
            signedCacheScope: nil,
            issuedAt: now
        )

        var phases: [SovereignRequestGatePhase] = []
        var ecdhCalls = 0
        var served = CoordinatorServedRequests()

        let decrypted = try gate.verifyAndDecrypt(
            built.request,
            senderPublicKey: built.senderPubKey,
            ciphertext: built.ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            onPhase: { phases.append($0) },
            ecdhDecrypt: { verified, kp in
                ecdhCalls += 1
                return try kp.decrypt(senderPublicKey: verified.senderPublicKey, ciphertext: verified.ciphertext)
            }
        )
        #expect(decrypted == expectedPlaintext)
        #expect(ecdhCalls == 1)
        #expect(phases == [
            .policyCheckStarted,
            .jwsVerifyStarted,
            .jwsVerifySucceeded,
            .ecdhDecryptStarted,
            .ecdhDecryptSucceeded,
        ])

        // Replaying the exact same JWS fails closed BEFORE touching ECDH.
        #expect(throws: SovereignRequestGateError.signatureRefused(.alreadyServed)) {
            try gate.verifyAndDecrypt(
                built.request,
                senderPublicKey: built.senderPubKey,
                ciphertext: built.ciphertext,
                using: providerKeyPair,
                now: now,
                served: &served,
                ecdhDecrypt: { _, _ in
                    ecdhCalls += 1
                    Issue.record("ECDH must NEVER run on a replayed JWS")
                    return Data()
                }
            )
        }
        #expect(ecdhCalls == 1)
    }

    @Test func tamperedHeaderWrongAlgTypUnknownKidTamperedBodyStaleAndMismatchedScopeAllFailBeforeECDH() throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let rogueKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let gate = try SovereignRequestGate(verifier: verifier, sealedCacheMetadataMode: .only)
        let now = Date()
        let body = Data(#"{"messages":[{"role":"user","content":"probe"}]}"#.utf8)

        var served = CoordinatorServedRequests()
        var ecdhCalls = 0
        let forbiddenECDH: (SovereignVerifiedRequest, NodeKeyPair) throws -> Data = { _, _ in
            ecdhCalls += 1
            Issue.record("ECDH must NEVER run on invalid signed_request JWS")
            return Data()
        }

        // 1. Unknown kid (signed with rogue key)
        let unknownKid = try makeJWSRequest(
            id: "jws-unknown-kid", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: rogueKey, issuedAt: now)
        #expect(throws: SovereignRequestGateError.signatureRefused(.unknownKey)) {
            try gate.verifyAndDecrypt(
                unknownKid.request, senderPublicKey: unknownKid.senderPubKey, ciphertext: unknownKid.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 2. Wrong alg ("EdDSA" instead of RFC 9864 "Ed25519") even when signed by the real key!
        let base = try makeJWSRequest(
            id: "jws-wrong-alg", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, issuedAt: now)
        let parts = base.jws.split(separator: ".")
        let badAlgHeader = SovereignRequestJWS.base64URLNoPad(
            Data(#"{"alg":"EdDSA","kid":"\#(SovereignRequestJWS.keyID(of: coordinatorKey.publicKey))","typ":"darkbloom-inference-request+jws"}"#.utf8))
        let badAlgSigningInput = "\(badAlgHeader).\(parts[1])"
        let badAlgSig = SovereignRequestJWS.base64URLNoPad(try coordinatorKey.signature(for: Data(badAlgSigningInput.utf8)))
        var badAlgReq = base.request
        badAlgReq.signedRequest = "\(badAlgSigningInput).\(badAlgSig)"
        #expect(throws: SovereignRequestGateError.signatureRefused(.unknownKey)) {
            try gate.verifyAndDecrypt(
                badAlgReq, senderPublicKey: base.senderPubKey, ciphertext: base.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 3. Wrong typ
        let badTypHeader = SovereignRequestJWS.base64URLNoPad(
            Data(#"{"alg":"Ed25519","kid":"\#(SovereignRequestJWS.keyID(of: coordinatorKey.publicKey))","typ":"JWT"}"#.utf8))
        let badTypInput = "\(badTypHeader).\(parts[1])"
        let badTypSig = SovereignRequestJWS.base64URLNoPad(try coordinatorKey.signature(for: Data(badTypInput.utf8)))
        var badTypReq = base.request
        badTypReq.signedRequest = "\(badTypInput).\(badTypSig)"
        #expect(throws: SovereignRequestGateError.signatureRefused(.unknownKey)) {
            try gate.verifyAndDecrypt(
                badTypReq, senderPublicKey: base.senderPubKey, ciphertext: base.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 4. Tampered sealed_body_sha256 (mutated ciphertext after signing)
        let tamperedBody = try makeJWSRequest(
            id: "jws-tampered-body", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, issuedAt: now)
        var mutatedCipher = tamperedBody.ciphertext
        mutatedCipher[mutatedCipher.count - 1] ^= 0xFF
        #expect(throws: SovereignRequestGateError.signatureRefused(.badSignature)) {
            try gate.verifyAndDecrypt(
                tamperedBody.request, senderPublicKey: tamperedBody.senderPubKey, ciphertext: mutatedCipher,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 5. Stale issued_at_ms (> 300s old)
        let stale = try makeJWSRequest(
            id: "jws-stale", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, issuedAt: now.addingTimeInterval(-360))
        #expect(throws: SovereignRequestGateError.signatureRefused(.stale)) {
            try gate.verifyAndDecrypt(
                stale.request, senderPublicKey: stale.senderPubKey, ciphertext: stale.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 6. Mismatched outer vs signed cache_scope (outer nil, signed non-empty)
        let signedScopeMismatch = try makeJWSRequest(
            id: "jws-signed-scope", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, outerCacheScope: nil, signedCacheScope: "tenant-scope", issuedAt: now)
        #expect(throws: SovereignRequestGateError.signatureRefused(.badSignature)) {
            try gate.verifyAndDecrypt(
                signedScopeMismatch.request, senderPublicKey: signedScopeMismatch.senderPubKey,
                ciphertext: signedScopeMismatch.ciphertext, using: providerKeyPair, now: now,
                served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 7. Sovereign strict mode rejects non-empty cache_scope even when BOTH outer and signed match!
        let nonEmptyScope = try makeJWSRequest(
            id: "jws-both-scope", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, outerCacheScope: "tenant-scope", signedCacheScope: "tenant-scope", issuedAt: now)
        #expect(throws: SovereignRequestGateError.cleartextCacheScopeForbidden) {
            try gate.verifyAndDecrypt(
                nonEmptyScope.request, senderPublicKey: nonEmptyScope.senderPubKey,
                ciphertext: nonEmptyScope.ciphertext, using: providerKeyPair, now: now,
                served: &served, ecdhDecrypt: forbiddenECDH)
        }

        #expect(ecdhCalls == 0)
    }

    /// Live `CoordinatorClient` strict-mode test verifying `darkbloom-platform`
    /// `signed_request` JWS frames pass after `register_ack.sovereign_accepted=true`!
    @Test func coordinatorClientAcceptsSignedRequestJWSInStrictSovereignMode() async throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let strictVerifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let negotiation = SovereignSessionNegotiation()
        let hardware = HardwareInfo(
            machineModel: "Mac17,7", chipName: "Apple M5 Max", chipFamily: .m5, chipTier: .max,
            memoryGb: 128, memoryAvailableGb: 124,
            cpuCores: CpuCores(total: 18, performance: 12, efficiency: 6),
            gpuCores: 40, memoryBandwidthGbs: 614
        )
        let config = CoordinatorClientConfig(
            url: "",
            hardware: hardware,
            models: [],
            backendName: "mlx-swift",
            publicKey: providerKeyPair.publicKeyBase64,
            requestVerifier: CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: false),
            sovereignRequestVerifier: strictVerifier,
            sovereignMode: true,
            sovereignNegotiation: negotiation
        )
        let client = CoordinatorClient(
            config: config, stats: AtomicProviderStats(), state: ProviderState(), liveAPNsToken: { nil }
        )
        let (stream, continuation) = AsyncStream<CoordinatorEvent>.makeStream()
        await client.installEventContinuationForJWSTesting(continuation)

        // Acknowledge sovereign strict wire mode.
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(
                .registerAck(.init(sovereignAccepted: true, whisperLeakV1: false))),
            receivedAt: .now
        )
        #expect(negotiation.sovereignWireAccepted)

        // Valid `signed_request` JWS (no legacy `coordinator_signature`, empty `cache_scope`) passes!
        let validJWS = try makeJWSRequest(
            id: "platform-jws-ok",
            plaintext: Data(#"{"messages":[{"role":"user","content":"hi"}]}"#.utf8),
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            outerCacheScope: nil,
            signedCacheScope: nil
        )
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(validJWS.request)),
            receivedAt: .now
        )
        continuation.finish()

        var yielded: [String] = []
        for await event in stream {
            if case .inferenceRequest(let id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _) = event {
                yielded.append(id)
            }
        }
        #expect(yielded == ["platform-jws-ok"])
    }

    /// P1-C hardening test: Stage 1 `register.sovereign_posture` is freshly
    /// re-captured & re-signed on each registration/reconnect, AND
    /// `register.request_signing` advertises the pinned 43-char RFC 7638 `kid`.
    @Test func stage1RegistrationRefreshesPostureTimestampOnReconnectAndAdvertisesRequestSigningKID() throws {
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let signingKey = Curve25519.Signing.PrivateKey()
        let policy = SovereignServingModeTests.makePassingPolicy()
        let clock = SteppingClock(timestamps: [
            Date(timeIntervalSince1970: 1_800_000_000),
            Date(timeIntervalSince1970: 1_800_001_200), // +20 min on reconnect
        ])

        let hardware = HardwareInfo(
            machineModel: "Mac17,7", chipName: "Apple M5 Max", chipFamily: .m5, chipTier: .max,
            memoryGb: 128, memoryAvailableGb: 124,
            cpuCores: CpuCores(total: 18, performance: 12, efficiency: 6),
            gpuCores: 40, memoryBandwidthGbs: 614
        )
        let config = CoordinatorClientConfig(
            url: "wss://api.darkbloom.dev/ws/provider",
            hardware: hardware,
            models: [],
            backendName: "mlx-swift",
            sovereignRequestVerifier: verifier,
            sovereignMode: true,
            sovereignPostureProvider: {
                let posture = SovereignPostureVector.from(
                    policy: policy,
                    sovereignWireNegotiated: false,
                    whisperLeakNegotiatedActive: false,
                    osBuild: "26A428",
                    capturedAt: clock.next()
                )
                return try? SignedSovereignPostureEnvelope.sign(posture, coordinatorNonce: nil, using: signingKey)
            }
        )

        guard case .register(let reg1) = CoordinatorClientCodec.registrationMessage(from: config),
              case .register(let reg2) = CoordinatorClientCodec.registrationMessage(from: config)
        else {
            Issue.record("Expected register messages")
            return
        }

        // Verify `register.request_signing` carries the exact 43-char RFC 7638 kid.
        let expectedKid = SovereignRequestJWS.keyID(of: coordinatorKey.publicKey)
        #expect(reg1.requestSigning?.keys.map(\.keyID) == [expectedKid])

        // Verify Stage 1 posture timestamp advances on reconnect and both verify cleanly.
        let env1 = try #require(reg1.sovereignPosture)
        let env2 = try #require(reg2.sovereignPosture)
        #expect(env1.verifyEd25519(expectedPublicKey: signingKey.publicKey))
        #expect(env2.verifyEd25519(expectedPublicKey: signingKey.publicKey))
        let p1 = try #require(env1.decodeVerifiedPosture())
        let p2 = try #require(env2.decodeVerifiedPosture())
        #expect(p2.capturedAtUnixMs - p1.capturedAtUnixMs == 1_200_000)
    }
}

private extension CoordinatorClient {
    func installEventContinuationForJWSTesting(_ continuation: AsyncStream<CoordinatorEvent>.Continuation) {
        self.eventContinuation = continuation
    }
}

private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private let timestamps: [Date]
    private var idx = 0

    init(timestamps: [Date]) { self.timestamps = timestamps }

    func next() -> Date {
        lock.withLock {
            let value = timestamps[min(idx, timestamps.count - 1)]
            idx += 1
            return value
        }
    }
}
