import CryptoKit
import Foundation
import os
import Testing
@testable import ProviderCore

@Suite struct SEPEphemeralKeyAgreementTests {
    @Test func opensWithBothCoordinatorSignatureFormats() throws {
        let fixture = Fixture()
        let manager = try fixture.manager()
        let envelope = try fixture.seal(to: manager)
        let legacyAuth = try fixture.authenticate(envelope)
        let jws = try fixture.blindFrame(for: envelope).signedRequest
        let blindAuth = try fixture.authenticateJWS(jws, envelope: envelope)

        #expect(legacyAuth == blindAuth)
        #expect(try fixture.open(envelope, with: manager, auth: legacyAuth) == fixture.plaintext)
        #expect(try fixture.open(envelope, with: manager, auth: blindAuth) == fixture.plaintext)
        let payload = try envelope.decodedPayload()
        #expect(try envelope.sealedBodyDigest() == CoordinatorRequestJWS.sealedBodySHA256(
            senderPublicKey: payload.senderPublicKey, ciphertext: payload.ciphertext))

        let blindFrame = try fixture.blindFrame(for: envelope)
        let verified = try BlindFrameCheck.verify(
            blindFrame, requestID: fixture.context.requestID, serviceReservationID: fixture.context.serviceReservationID,
            ownPublicKey: fixture.recipient, senderPublicKey: payload.senderPublicKey, ciphertext: payload.ciphertext,
            pins: [fixture.pin], now: fixture.now).get()
        let frameAuth = try SEPVerifiedRequestAuth.verifiedBlindFrame(verified, x25519PublicKey: fixture.recipient)
        #expect(frameAuth == blindAuth)
        #expect(throws: SEPEphemeralKeyError.authenticationMismatch) {
            try SEPVerifiedRequestAuth.verifiedBlindFrame(verified, x25519PublicKey: Data(repeating: 1, count: 32))
        }
    }

    @Test func unsignedInvalidAndReplayedRequestsMakeNoKeyAgreementCalls() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(makeKey: keys.makeKey)
        let envelope = try fixture.seal(to: manager)
        let signed = try fixture.signedRequest(for: envelope)
        var unsigned = signed
        unsigned.coordinatorSignature = nil
        var forged = signed
        forged.coordinatorSignature?.signature = Data(repeating: 0, count: 64).base64EncodedString()
        var served = CoordinatorServedRequests()
        let permissive = CoordinatorRequestVerifier(keys: [fixture.coordinator.publicKey], requireSignature: false)

        func verify(_ request: CoordinatorMessage.InferenceRequest, with verifier: CoordinatorRequestVerifier) throws {
            _ = try SEPVerifiedRequestAuth.verifyCoordinatorSignature(request, envelope: envelope,
                x25519PublicKey: fixture.recipient, verifier: verifier, served: &served, now: fixture.now)
        }
        #expect(throws: SEPEphemeralKeyError.unauthenticatedRequest) { try verify(unsigned, with: permissive) }
        #expect(throws: SEPEphemeralKeyError.unauthenticatedRequest) { try verify(signed, with: .none) }
        #expect(throws: SEPEphemeralKeyError.unauthenticatedRequest) { try verify(forged, with: permissive) }
        try verify(signed, with: permissive)
        #expect(throws: SEPEphemeralKeyError.unauthenticatedRequest) { try verify(signed, with: permissive) }
        #expect(served.count == 1)

        for jws in [nil, "invalid"] {
            #expect(throws: SEPEphemeralKeyError.unauthenticatedRequest) {
                try fixture.authenticateJWS(jws, envelope: envelope)
            }
        }
        #expect(keys.keyAgreementCalls == 0)
    }

    @Test func mismatchedAuthenticationDoesNotAdvanceRotationOrTouchKeys() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(makeKey: keys.makeKey)
        let envelope = try fixture.seal(to: manager)
        let auth = try fixture.authenticate(envelope)
        let body = try envelope.decodedPayload().ciphertext
        let sender = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let otherSender = SEPEphemeralEnvelope(epoch: envelope.epoch,
            ephemeralPublicKey: sender.base64EncodedString(), ciphertext: envelope.ciphertext)
        let otherBody = SEPEphemeralEnvelope(epoch: envelope.epoch, ephemeralPublicKey: envelope.ephemeralPublicKey,
            ciphertext: (body + Data([0])).base64EncodedString())
        let expiredAt = fixture.now + SEPEphemeralKeyManager.minimumRotationTTL
        let wrongRequest = SEPEnvelopeContext(requestID: "other", serviceReservationID: fixture.context.serviceReservationID)
        let wrongReservation = SEPEnvelopeContext(requestID: fixture.context.requestID, serviceReservationID: "other")

        for (candidate, context) in [
            (otherSender, fixture.context), (otherBody, fixture.context),
            (envelope, wrongRequest), (envelope, wrongReservation),
        ] {
            #expect(throws: SEPEphemeralKeyError.authenticationMismatch) {
                try manager.open(candidate, auth: auth, context: context, now: expiredAt)
            }
        }
        let otherFixture = Fixture()
        let otherRecipientAuth = try otherFixture.authenticate(envelope)
        #expect(throws: SEPEphemeralKeyError.authenticationMismatch) {
            try fixture.open(envelope, with: manager, auth: otherRecipientAuth, at: expiredAt)
        }
        #expect(keys.keys.count == 1)
        #expect(keys.keyAgreementCalls == 0)
        #expect(keys.keys.first?.invalidations == 0)
    }

    @Test func invalidPeerPointsMakeNoKeyAgreementCalls() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(makeKey: keys.makeKey)
        let valid = try fixture.seal(to: manager)
        let validSender = try valid.decodedPayload().senderPublicKey
        let recipient = try manager.currentPublicKeyX963(now: fixture.now)
        let zero = Data(repeating: 0, count: 32)
        let one = Data(repeating: 0, count: 31) + Data([1])
        let p = Data([
            0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        ])
        let abovePrime = p.prefix(19) + Data([1]) + Data(repeating: 0, count: 12)
        let invalid: [Data] = [
            Data([0x02]) + validSender.dropFirst().prefix(32), // Compressed
            Data(validSender.dropFirst()),                     // Raw coordinates
            Data([0x00]) + zero + zero,                         // Point at infinity encoding prefix
            Data([0x04]) + zero + zero,
            Data([0x04]) + zero + one,
            Data([0x04]) + one + zero,
            Data([0x04]) + one + one,                          // Off curve
            Data([0x04]) + p + one,
            Data([0x04]) + one + p,
            Data([0x04]) + abovePrime + one,
            recipient,                                        // Reflection
        ]
        let auth = try fixture.authenticate(valid)
        for peer in invalid {
            let envelope = SEPEphemeralEnvelope(epoch: valid.epoch, ephemeralPublicKey: peer.base64EncodedString(),
                ciphertext: valid.ciphertext)
            #expect(throws: SEPEphemeralKeyError.invalidPeerPublicKey) {
                try SEPEphemeralEnvelope.validatePeerPublicKey(peer, rejectingSelf: recipient)
            }
            if peer.count == 65 {
                let invalidPeerAuth = try fixture.authenticate(envelope)
                #expect(throws: SEPEphemeralKeyError.invalidPeerPublicKey) {
                    try fixture.open(envelope, with: manager, auth: invalidPeerAuth)
                }
            } else {
                #expect(throws: SEPEphemeralKeyError.invalidPeerPublicKey) { try fixture.authenticate(envelope) }
                #expect(throws: SEPEphemeralKeyError.invalidPeerPublicKey) {
                    try fixture.open(envelope, with: manager, auth: auth)
                }
            }
        }
        #expect(keys.keyAgreementCalls == 0)
    }

    @Test func malformedFramesAndUnknownEpochMakeNoKeyAgreementCalls() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(makeKey: keys.makeKey)
        let valid = try fixture.seal(to: manager)
        let auth = try fixture.authenticate(valid)
        let unknown = SEPEphemeralEnvelope(epoch: valid.epoch + 10, ephemeralPublicKey: valid.ephemeralPublicKey,
            ciphertext: valid.ciphertext)
        #expect(throws: SEPEphemeralKeyError.unknownOrExpiredEpoch) {
            try fixture.open(unknown, with: manager, auth: auth)
        }
        let future = SEPEphemeralEnvelope(version: 2, epoch: valid.epoch,
            ephemeralPublicKey: valid.ephemeralPublicKey, ciphertext: valid.ciphertext)
        #expect(throws: SEPEphemeralKeyError.unsupportedEnvelopeVersion) {
            try fixture.open(future, with: manager, auth: auth)
        }
        let badBase64 = SEPEphemeralEnvelope(epoch: valid.epoch, ephemeralPublicKey: "!",
            ciphertext: valid.ciphertext)
        let shortBody = SEPEphemeralEnvelope(epoch: valid.epoch, ephemeralPublicKey: valid.ephemeralPublicKey,
            ciphertext: Data(repeating: 0, count: 27).base64EncodedString())
        for invalid in [badBase64, shortBody] {
            #expect(throws: SEPEphemeralKeyError.malformedEnvelope) {
                try fixture.open(invalid, with: manager, auth: auth)
            }
        }
        #expect(keys.keyAgreementCalls == 0)
    }

    @Test func validatesRotationAndGraceBoundsBeforeCreatingAKey() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        for ttl: TimeInterval in [899.999, 3600.001, .infinity, .nan] {
            #expect(throws: SEPEphemeralKeyError.invalidRotationTTL) {
                try fixture.manager(ttl: ttl, makeKey: keys.makeKey)
            }
        }
        for grace: TimeInterval in [-0.001, 300.001, .infinity, .nan] {
            #expect(throws: SEPEphemeralKeyError.invalidGracePeriod) {
                try fixture.manager(grace: grace, makeKey: keys.makeKey)
            }
        }
        #expect(throws: SEPEphemeralKeyError.invalidPeerPublicKey) {
            try SEPEphemeralKeyManager(x25519PublicKey: Data(repeating: 0, count: 31),
                now: fixture.now, makeKey: keys.makeKey)
        }
        #expect(keys.keys.isEmpty)
        for (ttl, grace): (TimeInterval, TimeInterval) in [(900, 0), (3600, 300)] {
            let manager = try fixture.manager(ttl: ttl, grace: grace, makeKey: keys.makeKey)
            let advertisement = try #require(manager.currentAdvertisement(now: fixture.now))
            #expect(advertisement.expiresAtMs - advertisement.issuedAtMs == Int64(ttl * 1000))
        }
    }

    @Test func rotatesAtExpiryAndInvalidatesThePreviousKeyAtTheGraceBoundary() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(grace: 10, makeKey: keys.makeKey)
        let envelope = try fixture.seal(to: manager)
        let expiresAt = fixture.now + SEPEphemeralKeyManager.minimumRotationTTL
        let auth = try fixture.authenticate(envelope, at: expiresAt - 1)
        #expect(try manager.currentEpoch(now: expiresAt - 0.001) == envelope.epoch)
        #expect(try manager.currentEpoch(now: expiresAt) == envelope.epoch + 1)
        #expect(keys.keys.count == 2)
        #expect(keys.keys.first?.invalidations == 0)
        #expect(try fixture.open(envelope, with: manager, auth: auth, at: expiresAt + 9) == fixture.plaintext)
        let calls = keys.keyAgreementCalls
        #expect(throws: SEPEphemeralKeyError.unknownOrExpiredEpoch) {
            try fixture.open(envelope, with: manager, auth: auth, at: expiresAt + 10)
        }
        #expect(keys.keyAgreementCalls == calls)
        #expect(keys.keys.first?.invalidations == 1)
        #expect(keys.keys.last?.invalidations == 0)
    }

    @Test func clockJumpPastGraceDoesNotExtendIt() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(grace: 10, makeKey: keys.makeKey)
        let envelope = try fixture.seal(to: manager)
        let auth = try fixture.authenticate(envelope)
        let afterGrace = fixture.now + SEPEphemeralKeyManager.minimumRotationTTL + 20
        #expect(throws: SEPEphemeralKeyError.unknownOrExpiredEpoch) {
            try fixture.open(envelope, with: manager, auth: auth, at: afterGrace)
        }
        #expect(keys.keyAgreementCalls == 0)
        #expect(keys.keys.first?.invalidations == 1)
        #expect(try manager.currentEpoch(now: afterGrace) == envelope.epoch + 1)
    }

    @Test func explicitRotationAndTeardownInvalidateOwnedKeys() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let manager = try fixture.manager(grace: 10, makeKey: keys.makeKey)
        let envelope = try fixture.seal(to: manager)
        let oldPublicKey = try manager.currentPublicKeyX963(now: fixture.now)
        try manager.rotateNow(now: fixture.now + 1)
        #expect(try manager.currentEpoch(now: fixture.now + 1) == envelope.epoch + 1)
        #expect(try manager.currentPublicKeyX963(now: fixture.now + 1) != oldPublicKey)
        #expect(keys.keys.first?.invalidations == 0)
        manager.teardown()
        manager.teardown()
        #expect(keys.keys.map(\.invalidations) == [1, 1])
        #expect(manager.currentAdvertisement(now: fixture.now + 1) == nil)
        #expect(throws: SEPEphemeralKeyError.managerClosed) { try manager.rotateNow(now: fixture.now + 1) }
        let auth = try fixture.authenticate(envelope)
        #expect(throws: SEPEphemeralKeyError.managerClosed) {
            try fixture.open(envelope, with: manager, auth: auth, at: fixture.now + 1)
        }
        #expect(keys.keyAgreementCalls == 0)
    }

    @Test func failedRotationKeepsGraceAndRetriesWithoutSkippingAnEpoch() throws {
        let fixture = Fixture()
        let keys = KeyFactory()
        let fail = os.OSAllocatedUnfairLock(initialState: false)
        let manager = try fixture.manager(grace: 10) {
            if fail.withLock({ $0 }) { throw SEPEphemeralKeyError.encryptionFailed }
            return keys.makeKey()
        }
        let envelope = try fixture.seal(to: manager)
        let expiresAt = fixture.now + SEPEphemeralKeyManager.minimumRotationTTL
        let auth = try fixture.authenticate(envelope, at: expiresAt - 1)
        fail.withLock { $0 = true }
        #expect(manager.currentAdvertisement(now: expiresAt) == nil)
        #expect(keys.keys.map(\.invalidations) == [0])
        #expect(try fixture.open(envelope, with: manager, auth: auth, at: expiresAt + 9) == fixture.plaintext)
        let calls = keys.keyAgreementCalls
        #expect(throws: SEPEphemeralKeyError.encryptionFailed) {
            try fixture.open(envelope, with: manager, auth: auth, at: expiresAt + 10)
        }
        #expect(keys.keyAgreementCalls == calls)
        #expect(keys.keys.map(\.invalidations) == [1])
        fail.withLock { $0 = false }
        #expect(try manager.currentEpoch(now: expiresAt + 10) == envelope.epoch + 1)
        #expect(keys.keys.map(\.invalidations) == [1, 0])
    }

    @Test func advertisementBindingRejectsTampering() throws {
        let fixture = Fixture()
        let signer = TestAttestationSigner()
        let manager = try fixture.manager(signer: signer)
        let ad = try #require(manager.currentAdvertisement(now: fixture.now))
        let key = signer.key.publicKey.rawRepresentation
        #expect(ad.verifyBinding(signingPublicKeyRaw: key, x25519PublicKey: fixture.recipient))
        #expect(!ad.verifyBinding(signingPublicKeyRaw: key, x25519PublicKey: Fixture().recipient))
        #expect(!ad.verifyBinding(signingPublicKeyRaw: TestAttestationSigner().key.publicKey.rawRepresentation,
            x25519PublicKey: fixture.recipient))

        let otherPublicKey = SoftwareP256KeyAgreementKey().publicKeyX963.base64EncodedString()
        for (epoch, expiresAtMs, publicKey) in [
            (0 as UInt64, ad.expiresAtMs, ad.publicKey),
            (ad.epoch, ad.issuedAtMs, ad.publicKey),
            (ad.epoch + 1, ad.expiresAtMs, ad.publicKey),
            (ad.epoch, ad.expiresAtMs + 1, ad.publicKey),
            (ad.epoch, ad.expiresAtMs, otherPublicKey),
        ] {
            let tampered = SEPEphemeralKeyAdvertisement(publicKey: publicKey, epoch: epoch, issuedAtMs: ad.issuedAtMs,
                expiresAtMs: expiresAtMs, bindingSignature: ad.bindingSignature)
            #expect(!tampered.verifyBinding(signingPublicKeyRaw: key, x25519PublicKey: fixture.recipient))
        }
    }

    @Test func authenticatedEnvelopeStillBindsContextEpochAndCiphertext() throws {
        let fixture = Fixture()
        let manager = try fixture.manager()
        let envelope = try fixture.seal(to: manager)
        let auth = try fixture.authenticate(envelope)
        let context = SEPEnvelopeContext(requestID: fixture.context.requestID,
            serviceReservationID: fixture.context.serviceReservationID, additionalContext: Data([42]))
        #expect(throws: SEPEphemeralKeyError.decryptionFailed) {
            try manager.open(envelope, auth: auth, context: context, now: fixture.now)
        }

        var body = try envelope.decodedPayload().ciphertext
        body[body.startIndex + 12] ^= 0x01
        let tampered = SEPEphemeralEnvelope(epoch: envelope.epoch, ephemeralPublicKey: envelope.ephemeralPublicKey,
            ciphertext: body.base64EncodedString())
        let tamperedAuth = try fixture.authenticate(tampered)
        #expect(throws: SEPEphemeralKeyError.decryptionFailed) {
            try fixture.open(tampered, with: manager, auth: tamperedAuth)
        }

        // Seal using the same recipient and a different epoch or request context to isolate the transcript binding.
        let recipient = try manager.currentPublicKeyX963(now: fixture.now)
        let wrongEpochBody = try SEPEphemeralEnvelope.seal(fixture.plaintext, recipientPublicKeyX963: recipient,
            epoch: envelope.epoch + 1, context: fixture.context)
        let wrongEpoch = SEPEphemeralEnvelope(epoch: envelope.epoch, ephemeralPublicKey: wrongEpochBody.ephemeralPublicKey,
            ciphertext: wrongEpochBody.ciphertext)
        let wrongContexts = [
            SEPEnvelopeContext(requestID: "different", serviceReservationID: fixture.context.serviceReservationID,
                additionalContext: fixture.context.additionalContext),
            SEPEnvelopeContext(requestID: fixture.context.requestID, additionalContext: fixture.context.additionalContext),
        ]
        let wrongContextBodies = try wrongContexts.map {
            try SEPEphemeralEnvelope.seal(fixture.plaintext, recipientPublicKeyX963: recipient,
                epoch: envelope.epoch, context: $0)
        }
        for invalid in [wrongEpoch] + wrongContextBodies {
            let validAuth = try fixture.authenticate(invalid)
            #expect(throws: SEPEphemeralKeyError.decryptionFailed) {
                try fixture.open(invalid, with: manager, auth: validAuth)
            }
        }
    }

    @Test(.enabled(if: SecureEnclave.isAvailable))
    func liveSecureEnclaveAgreementBindingRotationAndTeardown() throws {
        let fixture = Fixture()
        let signer = try SecureEnclaveIdentity()
        #expect(SEPEphemeralKeyManager.live(x25519PublicKey: fixture.recipient, signer: nil) == nil)
        let manager = try #require(SEPEphemeralKeyManager.live(x25519PublicKey: fixture.recipient,
            signer: signer, rotationTTL: SEPEphemeralKeyManager.minimumRotationTTL, gracePeriod: 10, now: fixture.now))
        let before = try #require(manager.currentAdvertisement(now: fixture.now))
        #expect(before.verifyBinding(signingPublicKeyRaw: signer.publicKeyRaw, x25519PublicKey: fixture.recipient))
        let oldEnvelope = try fixture.seal(to: manager)
        let oldAuth = try fixture.authenticate(oldEnvelope)
        #expect(try fixture.open(oldEnvelope, with: manager, auth: oldAuth) == fixture.plaintext)

        let rotation = fixture.now + SEPEphemeralKeyManager.minimumRotationTTL
        let graceAuth = try fixture.authenticate(oldEnvelope, at: rotation - 1)
        let after = try #require(manager.currentAdvertisement(now: rotation))
        #expect(after.epoch == before.epoch + 1)
        #expect(after.publicKey != before.publicKey)
        #expect(after.verifyBinding(signingPublicKeyRaw: signer.publicKeyRaw, x25519PublicKey: fixture.recipient))
        let fresh = try fixture.seal(to: manager, at: rotation)
        let freshAuth = try fixture.authenticate(fresh, at: rotation)
        #expect(try fixture.open(fresh, with: manager, auth: freshAuth, at: rotation) == fixture.plaintext)
        #expect(try fixture.open(oldEnvelope, with: manager, auth: graceAuth, at: rotation + 9) == fixture.plaintext)
        #expect(throws: SEPEphemeralKeyError.unknownOrExpiredEpoch) {
            try fixture.open(oldEnvelope, with: manager, auth: graceAuth, at: rotation + 10)
        }

        manager.teardown()
        #expect(throws: SEPEphemeralKeyError.managerClosed) {
            try fixture.open(fresh, with: manager, auth: freshAuth, at: rotation + 10)
        }
    }

    private struct Fixture {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recipient = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let coordinator = Curve25519.Signing.PrivateKey()
        let context = SEPEnvelopeContext(requestID: "request", serviceReservationID: "reservation",
            additionalContext: Data("testing".utf8))
        let plaintext = Data("sealed request".utf8)
        private let model = "fixture-model"

        var pin: CoordinatorRequestSigningPin {
            CoordinatorRequestSigningPin(publicKey: coordinator.publicKey,
                expiresAtMs: Int64((now + 3600).timeIntervalSince1970 * 1000))
        }

        func manager(
            signer: (any AttestationSigner)? = nil, ttl: TimeInterval = SEPEphemeralKeyManager.minimumRotationTTL,
            grace: TimeInterval = SEPEphemeralKeyManager.defaultGracePeriod,
            makeKey: @escaping @Sendable () throws -> any SEPEphemeralKeyAgreementKey = { SoftwareP256KeyAgreementKey() }
        ) throws -> SEPEphemeralKeyManager {
            try SEPEphemeralKeyManager(x25519PublicKey: recipient, signer: signer, rotationTTL: ttl,
                gracePeriod: grace, now: now, makeKey: makeKey)
        }

        func seal(to manager: SEPEphemeralKeyManager, at date: Date? = nil) throws -> SEPEphemeralEnvelope {
            let time = date ?? now
            return try SEPEphemeralEnvelope.seal(plaintext,
                recipientPublicKeyX963: manager.currentPublicKeyX963(now: time),
                epoch: manager.currentEpoch(now: time), context: context)
        }

        func open(_ envelope: SEPEphemeralEnvelope, with manager: SEPEphemeralKeyManager,
                  auth: SEPVerifiedRequestAuth, at date: Date? = nil) throws -> Data {
            try manager.open(envelope, auth: auth, context: context, now: date ?? now)
        }

        func signedRequest(for envelope: SEPEphemeralEnvelope, at date: Date? = nil) throws
            -> CoordinatorMessage.InferenceRequest {
            var request = CoordinatorMessage.InferenceRequest(requestId: context.requestID,
                serviceReservationID: context.serviceReservationID)
            let issuedAtMs = Int64((date ?? now).timeIntervalSince1970 * 1000)
            let keyID = CoordinatorRequestSignature.keyID(of: coordinator.publicKey)
            let statement = try CoordinatorRequestSignature.statement(keyID: keyID, issuedAtMs: issuedAtMs,
                model: model, request: request, recipientPublicKey: recipient, sealedBodyDigest: envelope.sealedBodyDigest())
            request.coordinatorSignature = try CoordinatorRequestSignature(keyID: keyID, issuedAtMs: issuedAtMs,
                model: model, signature: coordinator.signature(for: statement).base64EncodedString())
            return request
        }

        func authenticate(_ envelope: SEPEphemeralEnvelope, at date: Date? = nil) throws -> SEPVerifiedRequestAuth {
            var served = CoordinatorServedRequests()
            return try SEPVerifiedRequestAuth.verifyCoordinatorSignature(signedRequest(for: envelope, at: date),
                envelope: envelope, x25519PublicKey: recipient,
                verifier: CoordinatorRequestVerifier(keys: [coordinator.publicKey], requireSignature: true),
                served: &served, now: date ?? now)
        }

        func blindFrame(for envelope: SEPEphemeralEnvelope) throws -> BlindFrame {
            let meta = Data("meta".utf8)
            let timestamp = Int64(now.timeIntervalSince1970 * 1000)
            let payload: [String: Any] = [
                "issued_at_ms": timestamp,
                "request_id": context.requestID,
                "service_reservation_id": try #require(context.serviceReservationID),
                "model": model,
                "recipient_public_key": recipient.base64EncodedString(),
                "sealed_body_sha256": try envelope.sealedBodyDigest().base64EncodedString(),
                "blind": [
                    "v": 1,
                    "meta_sha256": Data(SHA256.hash(data: meta)).base64EncodedString(),
                    "model": model,
                    "max_tokens": 64,
                    "prompt_token_bound": 1024,
                    "traits": ["tools": false, "vision": false],
                    "account_binding": "fixture",
                    "client_nonce": "fixture",
                    "client_ts": timestamp,
                    "seal_set": [recipient.base64EncodedString()],
                    "client_public_key": envelope.ephemeralPublicKey,
                ] as [String: Any],
            ]
            let header = CoordinatorRequestJWS.protectedHeader(kid: pin.keyID)
            let input = CoordinatorRequestJWS.base64URL(Data(header.utf8)) + "."
                + CoordinatorRequestJWS.base64URL(try JSONSerialization.data(withJSONObject: payload))
            let signature = try coordinator.signature(for: Data(input.utf8))
            return BlindFrame(member: BlindFrameMember(version: 1, meta: meta),
                signedRequest: input + "." + CoordinatorRequestJWS.base64URL(signature))
        }

        func authenticateJWS(_ jws: String?, envelope: SEPEphemeralEnvelope) throws -> SEPVerifiedRequestAuth {
            try SEPVerifiedRequestAuth.verifyBlindJWS(jws, pins: [pin], requestID: context.requestID,
                serviceReservationID: context.serviceReservationID, envelope: envelope, x25519PublicKey: recipient,
                now: now)
        }
    }

    private final class KeySpy: SEPEphemeralKeyAgreementKey {
        private let key = SoftwareP256KeyAgreementKey()
        private let counts = os.OSAllocatedUnfairLock(initialState: (agreements: 0, invalidations: 0))

        var publicKeyX963: Data { key.publicKeyX963 }
        var agreements: Int { counts.withLock { $0.agreements } }
        var invalidations: Int { counts.withLock { $0.invalidations } }

        func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
            counts.withLock { $0.agreements += 1 }
            return try key.sharedSecret(with: peer)
        }

        func invalidate() {
            counts.withLock { $0.invalidations += 1 }
            key.invalidate()
        }
    }

    private final class KeyFactory: Sendable {
        private let created = os.OSAllocatedUnfairLock(initialState: [KeySpy]())
        var keys: [KeySpy] { created.withLock { $0 } }
        var keyAgreementCalls: Int { keys.reduce(0) { $0 + $1.agreements } }

        func makeKey() -> any SEPEphemeralKeyAgreementKey {
            let key = KeySpy()
            created.withLock { $0.append(key) }
            return key
        }
    }

    private struct TestAttestationSigner: AttestationSigner {
        let key = P256.Signing.PrivateKey()
        var publicKeyBase64: String { key.publicKey.rawRepresentation.base64EncodedString() }
        func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
    }
}
