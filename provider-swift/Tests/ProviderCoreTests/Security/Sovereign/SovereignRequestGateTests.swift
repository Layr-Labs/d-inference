#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@testable import ProviderCore

final class SovereignRequestGateTests: XCTestCase {
    private func makeSignedRequest(
        id: String,
        plaintext: Data,
        providerKeyPair: NodeKeyPair,
        coordinatorSigningKey: Curve25519.Signing.PrivateKey,
        cacheScope: String? = nil,
        issuedAt: Date = Date(),
        attachSignature: Bool = true
    ) throws -> (request: CoordinatorMessage.InferenceRequest, senderPubKey: Data, ciphertext: Data) {
        let sender = NodeKeyPair.generate()
        let ciphertext = try sender.encrypt(
            recipientPublicKey: providerKeyPair.publicKeyBytes,
            plaintext: plaintext
        )
        let payload = EncryptedPayload(
            ephemeralPublicKey: sender.publicKeyBase64,
            ciphertext: ciphertext.base64EncodedString()
        )
        var request = CoordinatorMessage.InferenceRequest(
            requestId: id,
            encryptedBody: payload,
            cacheScope: cacheScope,
            serviceReservationID: UUID().uuidString
        )

        if attachSignature {
            let keyID = CoordinatorRequestSignature.keyID(of: coordinatorSigningKey.publicKey)
            let issuedAtMs = Int64(issuedAt.timeIntervalSince1970 * 1000)
            let model = "qwen3.5-9b"
            let digest = CoordinatorRequestSignature.sealedBodyDigest(
                senderPublicKey: sender.publicKeyBytes,
                ciphertext: ciphertext
            )
            let statement = CoordinatorRequestSignature.statement(
                keyID: keyID,
                issuedAtMs: issuedAtMs,
                model: model,
                request: request,
                recipientPublicKey: providerKeyPair.publicKeyBytes,
                sealedBodyDigest: digest
            )
            let sig = try coordinatorSigningKey.signature(for: statement)
            request.coordinatorSignature = CoordinatorRequestSignature(
                keyID: keyID,
                issuedAtMs: issuedAtMs,
                model: model,
                signature: sig.base64EncodedString()
            )
        }

        return (request, sender.publicKeyBytes, ciphertext)
    }

    func testGateInitializationFailsClosedWithoutRequiredSignatureOrSealedCacheOnly() {
        let key = Curve25519.Signing.PrivateKey()

        XCTAssertThrowsError(try SovereignRequestGate(
            verifier: CoordinatorRequestVerifier(keys: [key.publicKey], requireSignature: false),
            sealedCacheMetadataMode: .only
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureEnforcementDisabled)
        }

        XCTAssertThrowsError(try SovereignRequestGate(
            verifier: CoordinatorRequestVerifier(keys: [], requireSignature: true),
            sealedCacheMetadataMode: .only
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureEnforcementDisabled)
        }

        XCTAssertThrowsError(try SovereignRequestGate(
            verifier: CoordinatorRequestVerifier(keys: [key.publicKey], requireSignature: true),
            sealedCacheMetadataMode: .off
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .sealedCacheMetadataNotOnly(.off))
        }
    }

    func testValidSignedRequestVerifiesJWSStrictlyBeforeX25519ECDH() throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let gate = try SovereignRequestGate(verifier: verifier, sealedCacheMetadataMode: .only)

        let expectedPlaintext = Data(#"{"model":"qwen3.5-9b","messages":[{"role":"user","content":"secret"}]}"#.utf8)
        let now = Date()
        let (request, senderPubKey, ciphertext) = try makeSignedRequest(
            id: "req-valid-01",
            plaintext: expectedPlaintext,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            cacheScope: nil,
            issuedAt: now
        )

        var phases: [SovereignRequestGatePhase] = []
        var ecdhCalls = 0
        var served = CoordinatorServedRequests()

        let decrypted = try gate.verifyAndDecrypt(
            request,
            senderPublicKey: senderPubKey,
            ciphertext: ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            onPhase: { phases.append($0) },
            ecdhDecrypt: { verified, keyPair in
                ecdhCalls += 1
                return try keyPair.decrypt(
                    senderPublicKey: verified.senderPublicKey,
                    ciphertext: verified.ciphertext
                )
            }
        )

        XCTAssertEqual(decrypted, expectedPlaintext)
        XCTAssertEqual(ecdhCalls, 1)
        XCTAssertEqual(phases, [
            .policyCheckStarted,
            .jwsVerifyStarted,
            .jwsVerifySucceeded,
            .ecdhDecryptStarted,
            .ecdhDecryptSucceeded,
        ])

        // Replaying the exact same signed request MUST fail BEFORE touching ECDH again.
        var replayPhases: [SovereignRequestGatePhase] = []
        XCTAssertThrowsError(try gate.verifyAndDecrypt(
            request,
            senderPublicKey: senderPubKey,
            ciphertext: ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            onPhase: { replayPhases.append($0) },
            ecdhDecrypt: { _, _ in
                ecdhCalls += 1
                XCTFail("ECDH must NEVER run on a replayed request")
                return Data()
            }
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureRefused(.alreadyServed))
        }
        XCTAssertEqual(ecdhCalls, 1)
        XCTAssertFalse(replayPhases.contains(.ecdhDecryptStarted))
    }

    func testUnsignedForgedStaleAndCleartextScopeRequestsNeverTouchECDH() throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let attackerKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let gate = try SovereignRequestGate(verifier: verifier, sealedCacheMetadataMode: .only)
        let now = Date()
        let body = Data(#"{"messages":[{"role":"user","content":"probe"}]}"#.utf8)

        var served = CoordinatorServedRequests()
        var ecdhCalls = 0
        let forbiddenECDH: (SovereignVerifiedRequest, NodeKeyPair) throws -> Data = { _, _ in
            ecdhCalls += 1
            XCTFail("X25519 ECDH must NEVER execute on rejected frames")
            return Data()
        }

        // 1. Unsigned request (chosen-input GoFetch / prefix-cache oracle)
        let unsigned = try makeSignedRequest(
            id: "req-unsigned",
            plaintext: body,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            attachSignature: false
        )
        XCTAssertThrowsError(try gate.verifyAndDecrypt(
            unsigned.request,
            senderPublicKey: unsigned.senderPubKey,
            ciphertext: unsigned.ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            ecdhDecrypt: forbiddenECDH
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureRefused(.unsigned))
        }

        // 2. Wrong signing key
        let wrongKey = try makeSignedRequest(
            id: "req-wrong-key",
            plaintext: body,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: attackerKey,
            issuedAt: now
        )
        XCTAssertThrowsError(try gate.verifyAndDecrypt(
            wrongKey.request,
            senderPublicKey: wrongKey.senderPubKey,
            ciphertext: wrongKey.ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            ecdhDecrypt: forbiddenECDH
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureRefused(.unknownKey))
        }

        // 3. Stale timestamp (> 300s old)
        let stale = try makeSignedRequest(
            id: "req-stale",
            plaintext: body,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            issuedAt: now.addingTimeInterval(-600)
        )
        XCTAssertThrowsError(try gate.verifyAndDecrypt(
            stale.request,
            senderPublicKey: stale.senderPubKey,
            ciphertext: stale.ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            ecdhDecrypt: forbiddenECDH
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureRefused(.stale))
        }

        // 4. Outer-frame cleartext cache_scope (violates SealedCacheMetadata = "only")
        let leakyScope = try makeSignedRequest(
            id: "req-cleartext-scope",
            plaintext: body,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            cacheScope: "victim-tenant-scope",
            issuedAt: now
        )
        XCTAssertThrowsError(try gate.verifyAndDecrypt(
            leakyScope.request,
            senderPublicKey: leakyScope.senderPubKey,
            ciphertext: leakyScope.ciphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            ecdhDecrypt: forbiddenECDH
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .cleartextCacheScopeForbidden)
        }

        // 5. Tampered ciphertext (chosen-ciphertext oracle against X25519)
        let valid = try makeSignedRequest(
            id: "req-tampered",
            plaintext: body,
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            issuedAt: now
        )
        var mutatedCiphertext = valid.ciphertext
        mutatedCiphertext[mutatedCiphertext.count - 1] ^= 0xFF
        XCTAssertThrowsError(try gate.verifyAndDecrypt(
            valid.request,
            senderPublicKey: valid.senderPubKey,
            ciphertext: mutatedCiphertext,
            using: providerKeyPair,
            now: now,
            served: &served,
            ecdhDecrypt: forbiddenECDH
        )) { error in
            XCTAssertEqual(error as? SovereignRequestGateError, .signatureRefused(.badSignature))
        }

        XCTAssertEqual(ecdhCalls, 0, "Zero X25519 private-key operations may run on any invalid request")
    }
}
