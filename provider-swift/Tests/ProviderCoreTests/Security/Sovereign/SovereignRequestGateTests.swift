#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import ProviderCore

@Suite("ZTEP v0 Sovereign Request Gate & Negotiated Wire Interop")
struct SovereignRequestGateTests {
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

    @Test func gateInitializationFailsClosedWithoutRequiredSignatureOrSealedCacheOnly() {
        let key = Curve25519.Signing.PrivateKey()

        #expect(throws: SovereignRequestGateError.signatureEnforcementDisabled) {
            try SovereignRequestGate(
                verifier: CoordinatorRequestVerifier(keys: [key.publicKey], requireSignature: false),
                sealedCacheMetadataMode: .only
            )
        }
        #expect(throws: SovereignRequestGateError.signatureEnforcementDisabled) {
            try SovereignRequestGate(
                verifier: CoordinatorRequestVerifier(keys: [], requireSignature: true),
                sealedCacheMetadataMode: .only
            )
        }
        #expect(throws: SovereignRequestGateError.sealedCacheMetadataNotOnly(.off)) {
            try SovereignRequestGate(
                verifier: CoordinatorRequestVerifier(keys: [key.publicKey], requireSignature: true),
                sealedCacheMetadataMode: .off
            )
        }
    }

    @Test func validSignedRequestVerifiesJWSStrictlyBeforeX25519ECDHAndBlocksReplay() throws {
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

        #expect(decrypted == expectedPlaintext)
        #expect(ecdhCalls == 1)
        #expect(phases == [
            .policyCheckStarted,
            .jwsVerifyStarted,
            .jwsVerifySucceeded,
            .ecdhDecryptStarted,
            .ecdhDecryptSucceeded,
        ])

        var replayPhases: [SovereignRequestGatePhase] = []
        #expect(throws: SovereignRequestGateError.signatureRefused(.alreadyServed)) {
            try gate.verifyAndDecrypt(
                request,
                senderPublicKey: senderPubKey,
                ciphertext: ciphertext,
                using: providerKeyPair,
                now: now,
                served: &served,
                onPhase: { replayPhases.append($0) },
                ecdhDecrypt: { _, _ in
                    ecdhCalls += 1
                    Issue.record("ECDH must NEVER run on a replayed request")
                    return Data()
                }
            )
        }
        #expect(ecdhCalls == 1)
        #expect(!replayPhases.contains(.ecdhDecryptStarted))
    }

    @Test func unsignedForgedStaleAndCleartextScopeRequestsNeverTouchECDH() throws {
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
            Issue.record("X25519 ECDH must NEVER execute on rejected frames")
            return Data()
        }

        let unsigned = try makeSignedRequest(
            id: "req-unsigned", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, attachSignature: false)
        #expect(throws: SovereignRequestGateError.signatureRefused(.unsigned)) {
            try gate.verifyAndDecrypt(
                unsigned.request, senderPublicKey: unsigned.senderPubKey, ciphertext: unsigned.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        let wrongKey = try makeSignedRequest(
            id: "req-wrong-key", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: attackerKey, issuedAt: now)
        #expect(throws: SovereignRequestGateError.signatureRefused(.unknownKey)) {
            try gate.verifyAndDecrypt(
                wrongKey.request, senderPublicKey: wrongKey.senderPubKey, ciphertext: wrongKey.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        let stale = try makeSignedRequest(
            id: "req-stale", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, issuedAt: now.addingTimeInterval(-600))
        #expect(throws: SovereignRequestGateError.signatureRefused(.stale)) {
            try gate.verifyAndDecrypt(
                stale.request, senderPublicKey: stale.senderPubKey, ciphertext: stale.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        let leakyScope = try makeSignedRequest(
            id: "req-cleartext-scope", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, cacheScope: "victim-tenant-scope", issuedAt: now)
        #expect(throws: SovereignRequestGateError.cleartextCacheScopeForbidden) {
            try gate.verifyAndDecrypt(
                leakyScope.request, senderPublicKey: leakyScope.senderPubKey, ciphertext: leakyScope.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        let valid = try makeSignedRequest(
            id: "req-tampered", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, issuedAt: now)
        var mutatedCiphertext = valid.ciphertext
        mutatedCiphertext[mutatedCiphertext.count - 1] ^= 0xFF
        #expect(throws: SovereignRequestGateError.signatureRefused(.badSignature)) {
            try gate.verifyAndDecrypt(
                valid.request, senderPublicKey: valid.senderPubKey, ciphertext: mutatedCiphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        #expect(ecdhCalls == 0)
    }

    /// Zero-regression rollout safety regression test (R2-P0-1):
    /// 1. Before `register_ack.sovereign_accepted == true` (legacy coordinator),
    ///    a sovereign-hardened M3+ Mac accepts unsigned frames and outer `cache_scope`
    ///    with ZERO regressions and keeps `whisperLeakV1Accepted == false`.
    /// 2. The instant `register_ack(sovereignAccepted: true, whisperLeakV1: true)`
    ///    arrives, the SAME client flips immediately to fail-closed JWS + sealed-only
    ///    `cache_scope` enforcement and enables `whisperLeakV1Accepted`.
    @Test func coordinatorClientInteroperatesWithLegacyCoordinatorsThenEnforcesStrictWireOnRegisterAck() async throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let legacyVerifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: false)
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
            requestVerifier: legacyVerifier,
            sovereignRequestVerifier: strictVerifier,
            sovereignMode: true,
            sovereignNegotiation: negotiation
        )
        let client = CoordinatorClient(
            config: config,
            stats: AtomicProviderStats(),
            state: ProviderState(),
            liveAPNsToken: { nil }
        )
        let (stream, continuation) = AsyncStream<CoordinatorEvent>.makeStream()
        await client.installEventContinuationForTesting(continuation)

        let body = Data(#"{"messages":[{"role":"user","content":"hello"}]}"#.utf8)

        // Phase 1: Legacy coordinator (no register_ack received yet) -> unsigned & outer cache_scope pass cleanly!
        #expect(!negotiation.sovereignWireAccepted)
        #expect(!negotiation.whisperLeakV1Accepted)
        let legacyUnsigned = try makeSignedRequest(
            id: "legacy-unsigned", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, cacheScope: "legacy-outer-scope", attachSignature: false)
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(legacyUnsigned.request)),
            receivedAt: .now
        )

        // Phase 2: Coordinator sends `register_ack(sovereign_accepted: true, whisper_leak_v1: true)`!
        let ack = CoordinatorMessage.RegisterAck(
            sovereignAccepted: true,
            whisperLeakV1: true,
            sovereignChallengeNonce: "fresh-nonce-123"
        )
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(.registerAck(ack)),
            receivedAt: .now
        )
        #expect(negotiation.sovereignWireAccepted)
        #expect(negotiation.whisperLeakV1Accepted)

        // Phase 3: Now unsigned & outer-cleartext cache_scope frames are REFUSED before ECDH!
        let postAckUnsigned = try makeSignedRequest(
            id: "sovereign-unsigned", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, attachSignature: false)
        let postAckLeakyScope = try makeSignedRequest(
            id: "sovereign-cleartext-scope", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, cacheScope: "leaked-scope")
        let postAckValid = try makeSignedRequest(
            id: "sovereign-valid", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, cacheScope: nil)

        for req in [postAckUnsigned.request, postAckLeakyScope.request, postAckValid.request] {
            await client.handleIncomingFrame(
                try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(req)),
                receivedAt: .now
            )
        }
        continuation.finish()

        var yieldedIDs: [String] = []
        for await event in stream {
            if case .inferenceRequest(let id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _) = event {
                yieldedIDs.append(id)
            }
        }
        #expect(yieldedIDs == ["legacy-unsigned", "sovereign-valid"])
    }

    /// R3-P2-7 regression test: `SovereignSessionNegotiation.reset()` on
    /// disconnect/reconnect clears `sovereignWireAccepted` and
    /// `whisperLeakV1Accepted`, so a subsequent connection to a legacy
    /// coordinator never inherits strict wire enforcement.
    @Test func sovereignSessionNegotiationResetsCleanlyOnReconnect() async throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let legacyVerifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: false)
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
            requestVerifier: legacyVerifier,
            sovereignRequestVerifier: strictVerifier,
            sovereignMode: true,
            sovereignNegotiation: negotiation
        )
        let client = CoordinatorClient(
            config: config,
            stats: AtomicProviderStats(),
            state: ProviderState(),
            liveAPNsToken: { nil }
        )
        let (stream, continuation) = AsyncStream<CoordinatorEvent>.makeStream()
        await client.installEventContinuationForTesting(continuation)

        // Session 1: coordinator acknowledges sovereign wire enforcement + Whisper Leak.
        let ack = CoordinatorMessage.RegisterAck(sovereignAccepted: true, whisperLeakV1: true)
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(.registerAck(ack)),
            receivedAt: .now
        )
        #expect(negotiation.sovereignWireAccepted)
        #expect(negotiation.whisperLeakV1Accepted)

        // Disconnect / reconnect resets negotiation state back to false.
        negotiation.reset()
        #expect(!negotiation.sovereignWireAccepted)
        #expect(!negotiation.whisperLeakV1Accepted)

        // Session 2 (legacy coordinator with no ack): unsigned frame is accepted cleanly.
        let body = Data(#"{"messages":[{"role":"user","content":"after-reconnect"}]}"#.utf8)
        let unsigned = try makeSignedRequest(
            id: "post-reconnect-legacy", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, attachSignature: false)
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(unsigned.request)),
            receivedAt: .now
        )
        continuation.finish()

        var yieldedIDs: [String] = []
        for await event in stream {
            if case .inferenceRequest(let id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _) = event {
                yieldedIDs.append(id)
            }
        }
        #expect(yieldedIDs == ["post-reconnect-legacy"])
    }
}

private extension CoordinatorClient {
    func installEventContinuationForTesting(_ continuation: AsyncStream<CoordinatorEvent>.Continuation) {
        self.eventContinuation = continuation
    }
}
