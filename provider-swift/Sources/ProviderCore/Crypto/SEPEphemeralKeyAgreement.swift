import CryptoKit
import Foundation
import os

public enum SEPEphemeralKeyError: Error, Sendable, Equatable {
    case invalidRotationTTL
    case invalidGracePeriod
    case managerClosed
    case hardwareSecureEnclaveUnavailable
    case unauthenticatedRequest
    case authenticationMismatch
    case unsupportedEnvelopeVersion
    case malformedEnvelope
    case invalidPeerPublicKey
    case unknownOrExpiredEpoch
    case decryptionFailed
    case encryptionFailed
}

public protocol SEPEphemeralKeyAgreementKey: Sendable {
    var publicKeyX963: Data { get }
    func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret
    func invalidate()
}

public final class HardwareSEPEphemeralKeyAgreementKey: SEPEphemeralKeyAgreementKey, @unchecked Sendable,
    CustomDebugStringConvertible, CustomReflectable {
    public let publicKeyX963: Data
    private let key: os.OSAllocatedUnfairLock<SecureEnclave.P256.KeyAgreement.PrivateKey?>

    public init() throws {
        guard SecureEnclave.isAvailable else { throw SEPEphemeralKeyError.hardwareSecureEnclaveUnavailable }
        let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey()
        publicKeyX963 = privateKey.publicKey.x963Representation
        key = os.OSAllocatedUnfairLock(uncheckedState: privateKey)
    }

    public func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try key.withLockUnchecked { privateKey in
            guard let privateKey else { throw SEPEphemeralKeyError.managerClosed }
            return try privateKey.sharedSecretFromKeyAgreement(with: peer)
        }
    }

    public func invalidate() { key.withLockUnchecked { $0 = nil } }
    deinit { invalidate() }

    public var debugDescription: String { "HardwareSEPEphemeralKeyAgreementKey(<redacted>)" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Software key for isolated tests of the envelope and key lifecycle.
final class SoftwareP256KeyAgreementKey: SEPEphemeralKeyAgreementKey, @unchecked Sendable,
    CustomDebugStringConvertible, CustomReflectable {
    let publicKeyX963: Data
    private let key: os.OSAllocatedUnfairLock<P256.KeyAgreement.PrivateKey?>

    init() {
        let privateKey = P256.KeyAgreement.PrivateKey()
        publicKeyX963 = privateKey.publicKey.x963Representation
        key = os.OSAllocatedUnfairLock(uncheckedState: privateKey)
    }

    func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        try key.withLockUnchecked { privateKey in
            guard let privateKey else { throw SEPEphemeralKeyError.managerClosed }
            return try privateKey.sharedSecretFromKeyAgreement(with: peer)
        }
    }

    func invalidate() { key.withLockUnchecked { $0 = nil } }
    deinit { invalidate() }

    var debugDescription: String { "SoftwareP256KeyAgreementKey(<redacted>)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct SEPEphemeralKeyAdvertisement: Codable, Sendable, Equatable {
    public static let currentProtocolVersion = 1
    public static let currentSuite = "sep-p256-ecdh-hkdf-sha256-aes256gcm-v1"
    private static let bindingDomain = Data("darkbloom-sep-ephemeral-key-agreement-binding-v1\0".utf8)

    public let protocolVersion: Int
    public let suite: String
    public let publicKey: String
    public let epoch: UInt64
    public let issuedAtMs: Int64
    public let expiresAtMs: Int64
    public let bindingSignature: String?

    public init(
        protocolVersion: Int = currentProtocolVersion, suite: String = currentSuite, publicKey: String,
        epoch: UInt64, issuedAtMs: Int64, expiresAtMs: Int64, bindingSignature: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.suite = suite
        self.publicKey = publicKey
        self.epoch = epoch
        self.issuedAtMs = issuedAtMs
        self.expiresAtMs = expiresAtMs
        self.bindingSignature = bindingSignature
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case suite
        case publicKey = "public_key"
        case epoch
        case issuedAtMs = "issued_at_ms"
        case expiresAtMs = "expires_at_ms"
        case bindingSignature = "binding_signature"
    }

    public static func bindingStatement(
        protocolVersion: Int = currentProtocolVersion, suite: String = currentSuite,
        signingPublicKeyRaw: Data, x25519PublicKey: Data, sepPublicKeyX963: Data,
        epoch: UInt64, issuedAtMs: Int64, expiresAtMs: Int64
    ) throws -> Data {
        bindingDomain + (try lengthPrefixed([
            Data(String(protocolVersion).utf8), Data(suite.utf8), signingPublicKeyRaw, x25519PublicKey,
            sepPublicKeyX963, Data(String(epoch).utf8), Data(String(issuedAtMs).utf8), Data(String(expiresAtMs).utf8),
        ]))
    }

    public func verifyBinding(signingPublicKeyRaw: Data, x25519PublicKey: Data) -> Bool {
        guard protocolVersion == Self.currentProtocolVersion, suite == Self.currentSuite,
              epoch > 0, expiresAtMs > issuedAtMs,
              x25519PublicKey.count == 32, let key = Data(base64Encoded: publicKey),
              (try? SEPEphemeralEnvelope.validatePeerPublicKey(key)) != nil,
              let bindingSignature, let signature = Data(base64Encoded: bindingSignature),
              let statement = try? Self.bindingStatement(
                  protocolVersion: protocolVersion, suite: suite, signingPublicKeyRaw: signingPublicKeyRaw,
                  x25519PublicKey: x25519PublicKey, sepPublicKeyX963: key,
                  epoch: epoch, issuedAtMs: issuedAtMs, expiresAtMs: expiresAtMs)
        else { return false }
        return SecureEnclaveIdentity.verify(signature: signature, for: statement, publicKey: signingPublicKeyRaw)
    }
}

public struct SEPEnvelopeContext: Sendable, Equatable {
    public let requestID: String
    public let serviceReservationID: String?
    public let additionalContext: Data

    public init(requestID: String, serviceReservationID: String? = nil, additionalContext: Data = Data()) {
        self.requestID = requestID
        self.serviceReservationID = serviceReservationID
        self.additionalContext = additionalContext
    }
}

public struct SEPEphemeralEnvelope: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    private static let domain = Data("darkbloom.sep-p256-ecdh.v1".utf8)
    private static let fieldModulus: [UInt8] = [
        0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
    ]

    public let version: Int
    public let epoch: UInt64
    public let ephemeralPublicKey: String
    public let ciphertext: String

    public init(version: Int = currentVersion, epoch: UInt64, ephemeralPublicKey: String, ciphertext: String) {
        self.version = version
        self.epoch = epoch
        self.ephemeralPublicKey = ephemeralPublicKey
        self.ciphertext = ciphertext
    }

    enum CodingKeys: String, CodingKey {
        case version, epoch
        case ephemeralPublicKey = "ephemeral_public_key"
        case ciphertext
    }

    public static func validatePeerPublicKey(
        _ x963Bytes: Data, rejectingSelf ownPublicKeyX963: Data? = nil
    ) throws -> P256.KeyAgreement.PublicKey {
        guard x963Bytes.count == 65, x963Bytes.first == 0x04, x963Bytes != ownPublicKeyX963 else {
            throw SEPEphemeralKeyError.invalidPeerPublicKey
        }
        let x = x963Bytes.dropFirst().prefix(32)
        let y = x963Bytes.suffix(32)
        guard x.contains(where: { $0 != 0 }), y.contains(where: { $0 != 0 }),
              x.lexicographicallyPrecedes(fieldModulus), y.lexicographicallyPrecedes(fieldModulus),
              let key = try? P256.KeyAgreement.PublicKey(x963Representation: x963Bytes),
              key.x963Representation == x963Bytes
        else { throw SEPEphemeralKeyError.invalidPeerPublicKey }
        return key
    }

    /// Decode wire framing before interpreting the sender bytes as a curve point.
    public func decodedPayload() throws -> (senderPublicKey: Data, ciphertext: Data) {
        guard version == Self.currentVersion else { throw SEPEphemeralKeyError.unsupportedEnvelopeVersion }
        guard let sender = Data(base64Encoded: ephemeralPublicKey),
              let body = Data(base64Encoded: ciphertext), body.count >= 12 + 16
        else { throw SEPEphemeralKeyError.malformedEnvelope }
        // A fixed sender width makes the coordinator's concatenated digest unambiguous.
        guard sender.count == 65 else { throw SEPEphemeralKeyError.invalidPeerPublicKey }
        return (sender, body)
    }

    public func sealedBodyDigest() throws -> Data {
        let payload = try decodedPayload()
        return CoordinatorRequestSignature.sealedBodyDigest(
            senderPublicKey: payload.senderPublicKey, ciphertext: payload.ciphertext)
    }

    public static func seal(
        _ plaintext: Data, recipientPublicKeyX963: Data, epoch: UInt64, context: SEPEnvelopeContext
    ) throws -> Self {
        let sender = P256.KeyAgreement.PrivateKey()
        let senderX963 = sender.publicKey.x963Representation
        let recipient = try validatePeerPublicKey(recipientPublicKeyX963, rejectingSelf: senderX963)
        let transcript = try transcript(version: currentVersion, epoch: epoch,
            recipient: recipientPublicKeyX963, sender: senderX963, context: context)
        let salt = try salt(recipient: recipientPublicKeyX963, sender: senderX963)
        do {
            let secret = try sender.sharedSecretFromKeyAgreement(with: recipient)
            var keyBytes = deriveKeyBytes(secret: secret, salt: salt, transcript: transcript)
            defer { keyBytes.withUnsafeMutableBytes { secureZero($0) } }
            let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: keyBytes), authenticating: transcript)
            guard let combined = box.combined else { throw SEPEphemeralKeyError.encryptionFailed }
            return Self(epoch: epoch, ephemeralPublicKey: senderX963.base64EncodedString(),
                ciphertext: combined.base64EncodedString())
        } catch {
            throw SEPEphemeralKeyError.encryptionFailed
        }
    }

    fileprivate static func transcript(
        version: Int, epoch: UInt64, recipient: Data, sender: Data, context: SEPEnvelopeContext
    ) throws -> Data {
        // A presence byte keeps an absent reservation distinct from a present empty ID.
        var reservation = Data([0])
        if let id = context.serviceReservationID {
            reservation = Data([1])
            reservation.append(contentsOf: id.utf8)
        }
        return domain + (try lengthPrefixed([
            Data(String(version).utf8), Data(String(epoch).utf8), recipient, sender,
            Data(context.requestID.utf8), reservation, context.additionalContext,
        ]))
    }

    fileprivate static func salt(recipient: Data, sender: Data) throws -> Data {
        try Data(SHA256.hash(data: lengthPrefixed([recipient, sender])))
    }

    fileprivate static func deriveKeyBytes(secret: SharedSecret, salt: Data, transcript: Data) -> [UInt8] {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: transcript, outputByteCount: 32)
            .withUnsafeBytes { Array($0) }
    }
}

public struct SEPVerifiedRequestAuth: Sendable, Equatable {
    private let recipient: Data
    private let requestID: Data
    private let reservationID: Data?
    private let sealedBodyDigest: Data

    private init(recipient: Data, requestID: String, reservationID: String?, sealedBodyDigest: Data) {
        self.recipient = recipient
        self.requestID = Data(requestID.utf8)
        self.reservationID = reservationID.map { Data($0.utf8) }
        self.sealedBodyDigest = sealedBodyDigest
    }

    public static func verifyCoordinatorSignature(
        _ request: CoordinatorMessage.InferenceRequest, envelope: SEPEphemeralEnvelope,
        x25519PublicKey: Data, verifier: CoordinatorRequestVerifier,
        served: inout CoordinatorServedRequests, now: Date = Date()
    ) throws -> Self {
        // The legacy signature encodes a missing reservation as an empty field.
        guard verifier.checksRequests, request.coordinatorSignature != nil,
              request.serviceReservationID?.isEmpty != true else {
            throw SEPEphemeralKeyError.unauthenticatedRequest
        }
        let payload = try envelope.decodedPayload()
        guard verifier.check(request, senderPublicKey: payload.senderPublicKey, ciphertext: payload.ciphertext,
            recipientPublicKey: x25519PublicKey, now: now, served: &served) == nil
        else { throw SEPEphemeralKeyError.unauthenticatedRequest }
        return Self(recipient: x25519PublicKey, requestID: request.requestId,
            reservationID: request.serviceReservationID, sealedBodyDigest: CoordinatorRequestSignature.sealedBodyDigest(
                senderPublicKey: payload.senderPublicKey, ciphertext: payload.ciphertext))
    }

    public static func verifyBlindJWS(
        _ jws: String?, pins: [CoordinatorRequestSigningPin], requestID: String, serviceReservationID: String?,
        envelope: SEPEphemeralEnvelope, x25519PublicKey: Data, now: Date = Date()
    ) throws -> Self {
        let payload = try envelope.decodedPayload()
        guard case .success(let verified) = CoordinatorRequestJWS.verify(
            jws, pins: pins, requestID: requestID, serviceReservationID: serviceReservationID,
            recipientPublicKey: x25519PublicKey, senderPublicKey: payload.senderPublicKey,
            ciphertext: payload.ciphertext, now: now)
        else { throw SEPEphemeralKeyError.unauthenticatedRequest }
        return try verifiedPayload(verified.payload, x25519PublicKey: x25519PublicKey)
    }

    static func verifiedBlindFrame(_ frame: VerifiedBlindFrame, x25519PublicKey: Data) throws -> Self {
        guard Data(base64Encoded: frame.terms.clientPublicKey)?.count == 65 else {
            throw SEPEphemeralKeyError.authenticationMismatch
        }
        return try verifiedPayload(frame.signature.payload, x25519PublicKey: x25519PublicKey)
    }

    private static func verifiedPayload(_ payload: SignedInferenceRequest, x25519PublicKey: Data) throws -> Self {
        guard x25519PublicKey.count == 32, Data(base64Encoded: payload.recipientPublicKey) == x25519PublicKey,
              let digest = Data(base64Encoded: payload.sealedBodySHA256), digest.count == 32
        else { throw SEPEphemeralKeyError.authenticationMismatch }
        return Self(recipient: x25519PublicKey, requestID: payload.requestID,
            reservationID: payload.serviceReservationID, sealedBodyDigest: digest)
    }

    fileprivate func matches(recipient: Data, context: SEPEnvelopeContext, digest: Data) -> Bool {
        self.recipient == recipient && requestID == Data(context.requestID.utf8)
            && reservationID == context.serviceReservationID.map { Data($0.utf8) }
            && sealedBodyDigest == digest
    }
}

public final class SEPEphemeralKeyManager: Sendable {
    public static let minimumRotationTTL: TimeInterval = 900
    public static let maximumRotationTTL: TimeInterval = 3600
    public static let defaultRotationTTL: TimeInterval = 1800
    public static let defaultGracePeriod: TimeInterval = 120

    private struct Slot: Sendable {
        let key: any SEPEphemeralKeyAgreementKey
        let advertisement: SEPEphemeralKeyAdvertisement
        let expiresAt: Date
    }

    private struct State: Sendable {
        var current: Slot?
        var previous: (slot: Slot, graceEndsAt: Date)?
        var lastEpoch: UInt64

        mutating func retireCurrent(gracePeriod: TimeInterval, now: Date) {
            guard let current else { return }
            previous?.slot.key.invalidate()
            previous = nil
            self.current = nil
            let graceEndsAt = min(now, current.expiresAt).addingTimeInterval(gracePeriod)
            if now < graceEndsAt {
                previous = (current, graceEndsAt)
            } else {
                current.key.invalidate()
            }
        }
    }

    private let x25519PublicKey: Data
    private let signer: (any AttestationSigner)?
    private let rotationTTL: TimeInterval
    private let gracePeriod: TimeInterval
    private let makeKey: @Sendable () throws -> any SEPEphemeralKeyAgreementKey
    // A nil state means permanent teardown, including in the presence of concurrent readers.
    private let state: os.OSAllocatedUnfairLock<State?>

    public static func live(
        x25519PublicKey: Data, signer: (any AttestationSigner)?,
        rotationTTL: TimeInterval = defaultRotationTTL, gracePeriod: TimeInterval = defaultGracePeriod,
        now: Date = Date()
    ) -> SEPEphemeralKeyManager? {
        guard SecureEnclave.isAvailable, let signer else { return nil }
        return try? Self(x25519PublicKey: x25519PublicKey, signer: signer,
            rotationTTL: rotationTTL, gracePeriod: gracePeriod, now: now,
            makeKey: { try HardwareSEPEphemeralKeyAgreementKey() })
    }

    public init(
        x25519PublicKey: Data, signer: (any AttestationSigner)? = nil,
        rotationTTL: TimeInterval = defaultRotationTTL, gracePeriod: TimeInterval = defaultGracePeriod,
        now: Date = Date(), makeKey: @escaping @Sendable () throws -> any SEPEphemeralKeyAgreementKey
    ) throws {
        guard x25519PublicKey.count == 32 else {
            throw SEPEphemeralKeyError.invalidPeerPublicKey
        }
        guard (Self.minimumRotationTTL...Self.maximumRotationTTL).contains(rotationTTL) else {
            throw SEPEphemeralKeyError.invalidRotationTTL
        }
        guard (0...min(300, rotationTTL / 2)).contains(gracePeriod) else {
            throw SEPEphemeralKeyError.invalidGracePeriod
        }
        self.x25519PublicKey = x25519PublicKey
        self.signer = signer
        self.rotationTTL = rotationTTL
        self.gracePeriod = gracePeriod
        self.makeKey = makeKey
        let current = try Self.makeSlot(epoch: 1, now: now, rotationTTL: rotationTTL,
            x25519PublicKey: x25519PublicKey, signer: signer, makeKey: makeKey)
        state = os.OSAllocatedUnfairLock(initialState: State(current: current, lastEpoch: 1))
    }

    public func currentAdvertisement(now: Date = Date()) -> SEPEphemeralKeyAdvertisement? {
        try? withCurrentSlot(now: now) { $0.advertisement }
    }

    public func currentEpoch(now: Date = Date()) throws -> UInt64 {
        try withCurrentSlot(now: now) { $0.advertisement.epoch }
    }

    public func currentPublicKeyX963(now: Date = Date()) throws -> Data {
        try withCurrentSlot(now: now) { $0.key.publicKeyX963 }
    }

    public func rotateNow(now: Date = Date()) throws {
        try state.withLock { state in
            guard state != nil else { throw SEPEphemeralKeyError.managerClosed }
            _ = try advance(&state!, now: now, forceRotation: true)
        }
    }

    public func teardown() {
        state.withLock { state in
            state?.current?.key.invalidate()
            state?.previous?.slot.key.invalidate()
            state = nil
        }
    }

    deinit { teardown() }

    public func open(
        _ envelope: SEPEphemeralEnvelope, auth: SEPVerifiedRequestAuth,
        context: SEPEnvelopeContext, now: Date = Date()
    ) throws -> Data {
        let payload = try envelope.decodedPayload()
        let digest = CoordinatorRequestSignature.sealedBodyDigest(
            senderPublicKey: payload.senderPublicKey, ciphertext: payload.ciphertext)
        guard auth.matches(recipient: x25519PublicKey, context: context, digest: digest) else {
            throw SEPEphemeralKeyError.authenticationMismatch
        }

        // Hold the lock only across slot selection and Secure Enclave ECDH so
        // rotation and teardown wait for an active key agreement without
        // blocking on AEAD decryption of large payloads.
        let (secret, transcript, salt): (SharedSecret, Data, Data) = try state.withLock { state in
            guard state != nil else { throw SEPEphemeralKeyError.managerClosed }
            let current: Slot?
            do {
                current = try advance(&state!, now: now)
            } catch {
                // A failed replacement does not revoke an unexpired grace slot.
                guard state?.previous?.slot.advertisement.epoch == envelope.epoch else { throw error }
                current = nil
            }
            let slot = current?.advertisement.epoch == envelope.epoch ? current : state?.previous?.slot
            guard let slot, slot.advertisement.epoch == envelope.epoch else {
                throw SEPEphemeralKeyError.unknownOrExpiredEpoch
            }
            let recipient = slot.key.publicKeyX963
            let peer = try SEPEphemeralEnvelope.validatePeerPublicKey(payload.senderPublicKey, rejectingSelf: recipient)
            let transcript = try SEPEphemeralEnvelope.transcript(
                version: envelope.version, epoch: envelope.epoch, recipient: recipient,
                sender: payload.senderPublicKey, context: context)
            let salt = try SEPEphemeralEnvelope.salt(recipient: recipient, sender: payload.senderPublicKey)
            do {
                return (try slot.key.sharedSecret(with: peer), transcript, salt)
            } catch {
                throw SEPEphemeralKeyError.decryptionFailed
            }
        }
        do {
            var keyBytes = SEPEphemeralEnvelope.deriveKeyBytes(secret: secret, salt: salt, transcript: transcript)
            defer { keyBytes.withUnsafeMutableBytes { secureZero($0) } }
            return try AES.GCM.open(AES.GCM.SealedBox(combined: payload.ciphertext),
                using: SymmetricKey(data: keyBytes), authenticating: transcript)
        } catch {
            throw SEPEphemeralKeyError.decryptionFailed
        }
    }

    private func withCurrentSlot<T: Sendable>(now: Date, _ body: @Sendable (Slot) -> T) throws -> T {
        try state.withLock { state in
            guard state != nil else { throw SEPEphemeralKeyError.managerClosed }
            return body(try advance(&state!, now: now))
        }
    }

    private func advance(_ state: inout State, now: Date, forceRotation: Bool = false) throws -> Slot {
        if let previous = state.previous, now.timeIntervalSince(previous.graceEndsAt) >= 0 {
            previous.slot.key.invalidate()
            state.previous = nil
        }
        if let current = state.current {
            if now.timeIntervalSince(current.expiresAt) >= 0 {
                // Retire first so a failed key creation cannot keep an expired handle alive.
                state.retireCurrent(gracePeriod: gracePeriod, now: now)
            } else if !forceRotation {
                return current
            }
        }

        let next = try Self.makeSlot(epoch: state.lastEpoch + 1, now: now, rotationTTL: rotationTTL,
            x25519PublicKey: x25519PublicKey, signer: signer, makeKey: makeKey)
        state.retireCurrent(gracePeriod: gracePeriod, now: now)
        state.current = next
        state.lastEpoch = next.advertisement.epoch
        return next
    }

    private static func makeSlot(
        epoch: UInt64, now: Date, rotationTTL: TimeInterval, x25519PublicKey: Data,
        signer: (any AttestationSigner)?, makeKey: () throws -> any SEPEphemeralKeyAgreementKey
    ) throws -> Slot {
        let expiresAt = now.addingTimeInterval(rotationTTL)
        guard let issuedAtMs = Int64(exactly: (now.timeIntervalSince1970 * 1000).rounded(.down)),
              let expiresAtMs = Int64(exactly: (expiresAt.timeIntervalSince1970 * 1000).rounded(.down))
        else { throw SEPEphemeralKeyError.encryptionFailed }
        let key = try makeKey()
        do {
            let publicKey = key.publicKeyX963
            _ = try SEPEphemeralEnvelope.validatePeerPublicKey(publicKey)
            let bindingSignature: String?
            if let signer {
                guard let raw = Data(base64Encoded: signer.publicKeyBase64), raw.count == 64 else {
                    throw SEPEphemeralKeyError.encryptionFailed
                }
                let statement = try SEPEphemeralKeyAdvertisement.bindingStatement(
                    signingPublicKeyRaw: raw, x25519PublicKey: x25519PublicKey, sepPublicKeyX963: publicKey,
                    epoch: epoch, issuedAtMs: issuedAtMs, expiresAtMs: expiresAtMs)
                bindingSignature = try signer.sign(statement).base64EncodedString()
            } else {
                bindingSignature = nil
            }
            let advertisement = SEPEphemeralKeyAdvertisement(publicKey: publicKey.base64EncodedString(),
                epoch: epoch, issuedAtMs: issuedAtMs, expiresAtMs: expiresAtMs, bindingSignature: bindingSignature)
            return Slot(key: key, advertisement: advertisement, expiresAt: expiresAt)
        } catch {
            key.invalidate()
            throw error
        }
    }
}

/// Each field is a UInt32 big-endian length followed by exactly that many bytes.
private func lengthPrefixed(_ fields: [Data]) throws -> Data {
    var output = Data()
    for field in fields {
        guard let length = UInt32(exactly: field.count) else { throw SEPEphemeralKeyError.malformedEnvelope }
        withUnsafeBytes(of: length.bigEndian) { output.append(contentsOf: $0) }
        output.append(field)
    }
    return output
}
