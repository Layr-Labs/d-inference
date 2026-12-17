// Provider half of the wire v2 session handshake: a fresh ephemeral X25519 key
// per connection offered in register, and verification of the coordinator's
// signed wire_v2 grant before any v2 traffic is accepted.

import CryptoKit
import Foundation

public struct WireV2Handshake: Sendable {
    public enum Refusal: Error, Sendable, Equatable {
        case wrongProtocol
        case sessionIDMismatch
        case badProviderKey
        case badCoordinatorKey
        case unknownKey
        case stale
        case future
        case badSignature
        case keyAgreementFailed
    }

    public let keyPair: NodeKeyPair
    public let sessionID: Data

    public init(keyPair: NodeKeyPair, sessionID: Data) throws {
        guard sessionID.count == WireV2.sessionIDLength else {
            throw WireV2.WireV2Error.invalidSessionIDLength(sessionID.count)
        }
        self.keyPair = keyPair
        self.sessionID = sessionID
    }

    /// A fresh ephemeral key pair and random 16-byte session id per connection
    /// attempt; a reconnect never reuses a key or session id.
    public static func generate() throws -> WireV2Handshake {
        var generator = SystemRandomNumberGenerator()
        let sessionID = Data((0..<WireV2.sessionIDLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        return try WireV2Handshake(keyPair: NodeKeyPair.generate(), sessionID: sessionID)
    }

    public var sessionIDBase64: String { sessionID.base64EncodedString() }
    public var sessionPublicKeyBase64: String { keyPair.publicKeyBase64 }

    /// Verifies a coordinator wire_v2 grant against this connection's handshake
    /// and returns the session keys. Follows the request-signature trust model:
    /// the grant is signed by the coordinator's request-signing key over the
    /// handshake transcript, the provider pins that key in its build
    /// (`CoordinatorRequestVerifier`), and `issued_at_ms` must be fresh.
    public func accept(
        grant: WireV2Grant,
        providerStaticPublicKeyBase64: String?,
        verifier: CoordinatorRequestVerifier,
        now: Date = Date()
    ) throws -> WireV2Keys {
        guard grant.protocolVersion == WireV2.protocolVersion else {
            throw Refusal.wrongProtocol
        }
        guard let grantSessionID = Data(base64Encoded: grant.sessionID),
              grantSessionID == sessionID else {
            throw Refusal.sessionIDMismatch
        }
        guard let providerStaticBase64 = providerStaticPublicKeyBase64,
              let providerStaticKey = Data(base64Encoded: providerStaticBase64),
              providerStaticKey.count == 32 else {
            throw Refusal.badProviderKey
        }
        guard let coordinatorKey = Data(base64Encoded: grant.coordinatorPublicKey),
              coordinatorKey.count == 32 else {
            throw Refusal.badCoordinatorKey
        }
        guard let signingKey = verifier.keys.values.first(where: {
            CoordinatorRequestJWS.keyID(of: $0) == grant.keyID
        }) else {
            throw Refusal.unknownKey
        }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        if nowMs - grant.issuedAtMs >= CoordinatorRequestJWS.freshnessMs {
            throw Refusal.stale
        }
        if grant.issuedAtMs - nowMs >= CoordinatorRequestJWS.freshnessMs {
            throw Refusal.future
        }
        let transcript = WireV2.handshakeTranscript(
            sessionID: sessionID,
            providerStaticPublicKey: providerStaticKey,
            providerSessionPublicKey: keyPair.publicKeyBytes,
            coordinatorSessionPublicKey: coordinatorKey,
            keyID: grant.keyID,
            issuedAtMs: grant.issuedAtMs)
        guard let signature = Data(base64Encoded: grant.signature),
              signature.count == 64,
              CoordinatorRequestJWS.isCanonicalScalar(Data(signature.suffix(32))),
              signingKey.isValidSignature(signature, for: transcript) else {
            throw Refusal.badSignature
        }
        let shared: Data
        do {
            shared = try keyPair.precomputeSharedKey(recipientPublicKey: coordinatorKey)
        } catch {
            throw Refusal.keyAgreementFailed
        }
        do {
            return try WireV2Keys(sessionID: sessionID, shared: shared)
        } catch {
            throw Refusal.keyAgreementFailed
        }
    }
}
