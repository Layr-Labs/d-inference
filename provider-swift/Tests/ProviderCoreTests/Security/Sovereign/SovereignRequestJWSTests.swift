#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Testing
@testable import ProviderCore

@Suite("ZTEP v0 Canonical RFC 7515/9864 signed_request JWS, 38 Shared Vectors & Outer-Field Smuggling")
struct SovereignRequestJWSTests {
    private func makeJWSRequest(
        id: String,
        plaintext: Data,
        providerKeyPair: NodeKeyPair,
        coordinatorSigningKey: Curve25519.Signing.PrivateKey,
        firstContentBudgetMs: Int64? = nil,
        promptWork: PromptWork? = nil,
        outerCacheScope: String? = nil,
        signedCacheScope: String? = nil,
        outerAnswerPrefill: Bool = false,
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
            firstContentBudgetMs: firstContentBudgetMs,
            promptWork: promptWork,
            cacheScope: signedCacheScope
        )
        mutatePayload?(&signedPayload)

        let jws = try SovereignRequestJWS.sign(signedPayload, using: coordinatorSigningKey)
        let request = CoordinatorMessage.InferenceRequest(
            requestId: id,
            encryptedBody: payloadBody,
            firstContentBudgetMs: firstContentBudgetMs,
            cacheScope: outerCacheScope,
            serviceReservationID: reservation,
            promptWork: promptWork,
            signedRequest: jws,
            answerPrefill: outerAnswerPrefill
        )
        return (request, sender.publicKeyBytes, ciphertext, jws)
    }

    // MARK: - RFC 8037 A.3 Golden Thumbprint (Non-Tautological)

    @Test func rfc8037A3GoldenThumbprintMatchesRFC8032Test1Key() throws {
        // RFC 8032 §7.1 TEST 1 public key -> RFC 8037 Appendix A.3 JWK thumbprint.
        let rfc8032Pub = try #require(Data(base64Encoded: "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo="))
        let pub = try Curve25519.Signing.PublicKey(rawRepresentation: rfc8032Pub)
        let kid = SovereignRequestJWS.keyID(of: pub)
        #expect(kid.count == 43)
        #expect(kid == "kPrK_qmxVWaYVA9wwBF6Iuo3vVzz7TxHCTwXBygrS4k")
    }

    // MARK: - All 38 Shared Cross-Repo Vectors (`Fixtures/request-signing-vectors.json`)

    @Test func all38SharedRequestSigningVectorsMatchPlatformContract() throws {
        let fixtureURL = try #require(
            Bundle.module.url(forResource: "request-signing-vectors", withExtension: "json", subdirectory: "Fixtures"),
            "missing Fixtures/request-signing-vectors.json"
        )
        let raw = try Data(contentsOf: fixtureURL)
        let doc = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let freshnessMs = try #require(doc["freshness_ms"] as? Int)
        let keysMap = try #require(doc["keys"] as? [String: [String: Any]])
        let verifierObj = try #require(doc["verifier"] as? [String: Any])
        let verifyAtMs = try #require(verifierObj["verify_at_ms"] as? Int64 ?? (verifierObj["verify_at_ms"] as? Int).map(Int64.init))
        let recipientB64 = try #require(verifierObj["recipient_public_key"] as? String)
        let recipientPub = try #require(Data(base64Encoded: recipientB64))
        let pinSpecs = try #require(verifierObj["pins"] as? [[String: Any]])
        let frames = try #require(doc["frames"] as? [[String: Any]])
        #expect(frames.count == 38)

        // Check every named key's RFC 7638 thumbprint matches the shared fixture.
        var namedKeys: [String: Curve25519.Signing.PublicKey] = [:]
        for (name, spec) in keysMap {
            let pubB64 = try #require(spec["public_key"] as? String)
            let expectedKid = try #require(spec["kid"] as? String)
            let pub = try Curve25519.Signing.PublicKey(rawRepresentation: try #require(Data(base64Encoded: pubB64)))
            #expect(SovereignRequestJWS.keyID(of: pub) == expectedKid, "kid mismatch for \(name)")
            namedKeys[name] = pub
        }

        let pins: [(publicKey: Curve25519.Signing.PublicKey, expiresAtMs: Int64?)] = try pinSpecs.map { pin in
            let keyName = try #require(pin["key"] as? String)
            let exp = (pin["expires_at_ms"] as? Int64) ?? (pin["expires_at_ms"] as? Int).map(Int64.init)
            return (try #require(namedKeys[keyName]), exp)
        }
        let verifier = CoordinatorRequestVerifier(
            pins: pins,
            requireSignature: true,
            freshness: TimeInterval(freshnessMs) / 1000.0
        )
        let now = Date(timeIntervalSince1970: TimeInterval(verifyAtMs) / 1000.0)

        let strictGate = try SovereignRequestGate(verifier: verifier, sealedCacheMetadataMode: .only)

        for frameEntry in frames {
            let name = try #require(frameEntry["name"] as? String)
            let expectObj = try #require(frameEntry["expect"] as? [String: Any])
            let expectedResult = try #require(expectObj["result"] as? String)
            let frameObj = try #require(frameEntry["frame"])
            let frameBytes = try JSONSerialization.data(withJSONObject: frameObj)
            guard case .inferenceRequest(let request) = try ProviderProtocolCodec.decodeCoordinatorMessage(from: frameBytes),
                  let enc = request.encryptedBody,
                  let senderPub = Data(base64Encoded: enc.ephemeralPublicKey),
                  let ciphertext = Data(base64Encoded: enc.ciphertext)
            else {
                Issue.record("Vector \(name): failed to decode CoordinatorMessage.inferenceRequest")
                continue
            }

            // Exercise the real live entry points:
            // - `CoordinatorRequestVerifier.checkReturningPayload` for every vector except
            //   `v1_signature_only` (where legacy mode intentionally keeps v1 compatibility),
            // - `SovereignRequestGate.verifyBeforeECDH` for every vector without an outer
            //   `cache_scope` (37/38 frames, including `v1_signature_only`!).
            let hasOuterScope = (request.cacheScope?.isEmpty == false)
            if name != "v1_signature_only" {
                var servedVerifier = CoordinatorServedRequests()
                let verifierOutcome = verifier.checkReturningPayload(
                    request,
                    senderPublicKey: senderPub,
                    ciphertext: ciphertext,
                    recipientPublicKey: recipientPub,
                    now: now,
                    served: &servedVerifier
                )
                if expectedResult == "serve" {
                    switch verifierOutcome {
                    case .success(let payload):
                        let verified = try #require(payload, "Vector \(name): expected decoded JWS payload")
                        let absent = (expectObj["absent"] as? [String]) ?? []
                        if absent.contains("prompt_work") {
                            #expect(verified.promptWork == nil, "Vector \(name): expected prompt_work absent")
                        }
                        if absent.contains("gemma_prompt_contract") {
                            #expect(verified.gemmaPromptContract == nil, "Vector \(name): expected gemma_prompt_contract absent")
                        }
                        if absent.contains("cache_scope") {
                            #expect(verified.cacheScope == nil, "Vector \(name): expected cache_scope absent")
                        }
                    case .failure(let refusal):
                        Issue.record("Vector \(name): verifier expected serve, got refusal \(refusal.rawValue)")
                    }
                } else {
                    switch verifierOutcome {
                    case .success:
                        Issue.record("Vector \(name): verifier expected refuse (\(expectObj["reason"] ?? "")), got serve")
                    case .failure(let refusal):
                        if name == "expired_key" {
                            #expect(refusal == .expiredKey)
                        } else if name == "stale_at_bound" || name == "future_at_bound" {
                            #expect(refusal == .stale)
                        }
                    }
                }
            }

            if !hasOuterScope {
                var servedGate = CoordinatorServedRequests()
                if expectedResult == "serve" {
                    let verified = try strictGate.verifyBeforeECDH(
                        request,
                        senderPublicKey: senderPub,
                        ciphertext: ciphertext,
                        recipientPublicKey: recipientPub,
                        now: now,
                        served: &servedGate
                    )
                    let absent = (expectObj["absent"] as? [String]) ?? []
                    if absent.contains("prompt_work") { #expect(verified.verifiedPayload.promptWork == nil) }
                    if absent.contains("gemma_prompt_contract") { #expect(verified.verifiedPayload.gemmaPromptContract == nil) }
                    if absent.contains("cache_scope") { #expect(verified.verifiedPayload.cacheScope == nil) }
                } else {
                    do {
                        _ = try strictGate.verifyBeforeECDH(
                            request,
                            senderPublicKey: senderPub,
                            ciphertext: ciphertext,
                            recipientPublicKey: recipientPub,
                            now: now,
                            served: &servedGate
                        )
                        Issue.record("Vector \(name): SovereignRequestGate expected refuse, got serve")
                    } catch let gateError as SovereignRequestGateError {
                        if name == "expired_key" {
                            #expect(gateError == .signatureRefused(.expiredKey))
                        } else if name == "v1_signature_only" {
                            #expect(gateError == .signatureRefused(.unsigned))
                        } else if name == "stale_at_bound" || name == "future_at_bound" {
                            #expect(gateError == .signatureRefused(.stale))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Strict JWS-Before-ECDH, v1 Refusal, Outer-Field Smuggling & Strict Base64URL

    @Test func sovereignStrictModeRefusesV1SignatureOnlyAndBlocksOuterFieldSmuggling() throws {
        let providerKeyPair = NodeKeyPair.generate()
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let verifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let gate = try SovereignRequestGate(verifier: verifier, sealedCacheMetadataMode: .only)
        let now = Date()
        let body = Data(#"{"messages":[{"role":"user","content":"smuggle-test"}]}"#.utf8)

        var served = CoordinatorServedRequests()
        var ecdhCalls = 0
        let forbiddenECDH: (SovereignVerifiedRequest, NodeKeyPair) throws -> Data = { _, _ in
            ecdhCalls += 1
            Issue.record("ECDH must NEVER execute on refused frames")
            return Data()
        }

        // 1. v1 `coordinator_signature` ONLY (no `signed_request`) MUST be refused in sovereign strict mode!
        let sender = NodeKeyPair.generate()
        let cipher = try sender.encrypt(recipientPublicKey: providerKeyPair.publicKeyBytes, plaintext: body)
        var v1Only = CoordinatorMessage.InferenceRequest(
            requestId: "v1-only-req",
            encryptedBody: EncryptedPayload(ephemeralPublicKey: sender.publicKeyBase64, ciphertext: cipher.base64EncodedString()),
            serviceReservationID: UUID().uuidString
        )
        let v1KeyID = CoordinatorRequestSignature.keyID(of: coordinatorKey.publicKey)
        let v1Issued = Int64(now.timeIntervalSince1970 * 1000)
        let v1Stmt = CoordinatorRequestSignature.statement(
            keyID: v1KeyID, issuedAtMs: v1Issued, model: "qwen3.5-9b", request: v1Only,
            recipientPublicKey: providerKeyPair.publicKeyBytes,
            sealedBodyDigest: CoordinatorRequestSignature.sealedBodyDigest(senderPublicKey: sender.publicKeyBytes, ciphertext: cipher))
        v1Only.coordinatorSignature = CoordinatorRequestSignature(
            keyID: v1KeyID, issuedAtMs: v1Issued, model: "qwen3.5-9b",
            signature: try coordinatorKey.signature(for: v1Stmt).base64EncodedString())
        #expect(throws: SovereignRequestGateError.signatureRefused(.unsigned)) {
            try gate.verifyAndDecrypt(
                v1Only, senderPublicKey: sender.publicKeyBytes, ciphertext: cipher,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 2. Outer `first_content_budget_ms` smuggled/mutated after signing MUST fail!
        let budgetSigned = try makeJWSRequest(
            id: "smuggle-budget", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, firstContentBudgetMs: 1500, issuedAt: now)
        var mutatedBudget = budgetSigned.request
        mutatedBudget.firstContentBudgetMs = 999_999
        #expect(throws: SovereignRequestGateError.signatureRefused(.badSignature)) {
            try gate.verifyAndDecrypt(
                mutatedBudget, senderPublicKey: budgetSigned.senderPubKey, ciphertext: budgetSigned.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 3. Outer `prompt_work` smuggled/mutated after signing MUST fail!
        let pwA = PromptWork(
            version: 1, source: "tokenizer", promptTokens: 100, upperBoundTokens: 120,
            promptContractID: "c1", modelArtifactHash: "h1", calibrationID: "cal1")
        let pwB = PromptWork(
            version: 1, source: "tokenizer", promptTokens: 9999, upperBoundTokens: 10000,
            promptContractID: "c1", modelArtifactHash: "h1", calibrationID: "cal1")
        let pwSigned = try makeJWSRequest(
            id: "smuggle-pw", plaintext: body, providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey, promptWork: pwA, issuedAt: now)
        var mutatedPW = pwSigned.request
        mutatedPW.promptWork = pwB
        #expect(throws: SovereignRequestGateError.signatureRefused(.badSignature)) {
            try gate.verifyAndDecrypt(
                mutatedPW, senderPublicKey: pwSigned.senderPubKey, ciphertext: pwSigned.ciphertext,
                using: providerKeyPair, now: now, served: &served, ecdhDecrypt: forbiddenECDH)
        }

        // 4. Strict canonical base64url rejects non-zero trailing bits (`AB` vs `AA` for 1 zero byte).
        #expect(SovereignRequestJWS.decodeBase64URLNoPadStrict("AA") == Data([0x00]))
        #expect(SovereignRequestJWS.decodeBase64URLNoPadStrict("AB") == nil)

        #expect(ecdhCalls == 0)
    }

    /// Live `CoordinatorClient` test verifying:
    /// 1. Valid `signed_request` JWS passes strict sovereign mode and yields
    ///    verified JWS payload fields (with unbound outer `answer_prefill: true` cleared to `false`!).
    /// 2. Clock skew is measured on `CoordinatorClient.lastVerifiedClockSkewMs`.
    @Test func coordinatorClientDispatchesVerifiedJWSPayloadClearsUnboundAnswerPrefillAndTracksClockSkew() async throws {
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

        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(
                .registerAck(.init(sovereignAccepted: true, whisperLeakV1: false))),
            receivedAt: .now
        )

        let pw = PromptWork(
            version: 1, source: "tokenizer", promptTokens: 512, upperBoundTokens: 520,
            promptContractID: "c1", modelArtifactHash: "h1", calibrationID: "cal1")
        let validJWS = try makeJWSRequest(
            id: "platform-jws-verified-payload",
            plaintext: Data(#"{"messages":[{"role":"user","content":"hi"}]}"#.utf8),
            providerKeyPair: providerKeyPair,
            coordinatorSigningKey: coordinatorKey,
            firstContentBudgetMs: 2500,
            promptWork: pw,
            outerCacheScope: nil,
            signedCacheScope: nil,
            outerAnswerPrefill: true // unbound outer flag MUST be cleared when JWS is verified!
        )
        await client.handleIncomingFrame(
            try ProviderProtocolCodec.encodeCoordinatorMessage(.inferenceRequest(validJWS.request)),
            receivedAt: .now
        )
        let skew = await client.lastVerifiedClockSkewMs
        #expect(skew != nil)
        continuation.finish()

        var observed: [(id: String, promptWork: PromptWork?, answerPrefill: Bool)] = []
        for await event in stream {
            if case .inferenceRequest(let id, _, _, _, _, _, _, _, _, _, _, _, _, let eventPW, _, _, let answerPrefill) = event {
                observed.append((id, eventPW, answerPrefill))
            }
        }
        #expect(observed.count == 1)
        #expect(observed[0].id == "platform-jws-verified-payload")
        #expect(observed[0].promptWork == pw)
        #expect(observed[0].answerPrefill == false, "Unbound outer answer_prefill MUST be cleared on signed_request JWS")
    }

    /// P1-C & R6-P1-1 regression test:
    /// 1. Stage 1 `register.sovereign_posture` is freshly re-captured & re-signed
    ///    on each registration/reconnect.
    /// 2. `register.request_signing` advertises the pinned 43-char RFC 7638 `kid`
    ///    and measured `clock_skew_ms`, while keeping `require_signature` omitted
    ///    (`nil` / `false`) prior to `register_ack{sovereign_accepted: true}` so
    ///    non-signing coordinators continue routing compliant M3+ Macs normally.
    @Test func stage1RegistrationRefreshesPostureTimestampOnReconnectAndOmitsRequireSignatureBeforeAck() throws {
        let coordinatorKey = Curve25519.Signing.PrivateKey()
        let legacyVerifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: false)
        let strictVerifier = CoordinatorRequestVerifier(keys: [coordinatorKey.publicKey], requireSignature: true)
        let signingKey = Curve25519.Signing.PrivateKey()
        let policy = SovereignServingModeTests.makePassingPolicy()
        let clock = SteppingClock(timestamps: [
            Date(timeIntervalSince1970: 1_800_000_000),
            Date(timeIntervalSince1970: 1_800_001_200),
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
            requestVerifier: legacyVerifier,
            sovereignRequestVerifier: strictVerifier,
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

        guard case .register(let reg1) = CoordinatorClientCodec.registrationMessage(from: config, requestSigningClockSkewMs: 42),
              case .register(let reg2) = CoordinatorClientCodec.registrationMessage(from: config, requestSigningClockSkewMs: -17)
        else {
            Issue.record("Expected register messages")
            return
        }

        let expectedKid = SovereignRequestJWS.keyID(of: coordinatorKey.publicKey)
        #expect(reg1.requestSigning?.keys.map(\.keyID) == [expectedKid])
        #expect(reg1.requestSigning?.requireSignature == nil,
                "R6-P1-1: auto-activated sovereign Macs MUST NOT advertise require_signature: true before register_ack")
        #expect(reg1.requestSigning?.clockSkewMs == 42)
        #expect(reg2.requestSigning?.clockSkewMs == -17)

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
