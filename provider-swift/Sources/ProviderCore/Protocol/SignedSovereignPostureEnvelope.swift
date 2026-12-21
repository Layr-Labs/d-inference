import CryptoKit
import Foundation

/// Cross-repo canonical wire envelope binding exact `posture_b64` bytes and a
/// fresh `coordinator_nonce` via length-prefixed SHA-256:
///
/// ```
/// clientDataHash = SHA256(
///     "darkbloom.sovereign.posture.v1\0"
///     || be32(len(posture_bytes)) || posture_bytes
///     || be32(len(nonce_bytes))   || nonce_bytes
/// )
/// ```
///
/// Shipping the exact signed `posture_b64` bytes lets Go (`darkbloom-platform`)
/// hash and verify the exact byte slice without reproducing Swift JSON formatting,
/// and binds directly into Apple App Attest `generateAssertion(keyID, hash: clientDataHash)`.
public struct SignedSovereignPostureEnvelope: Codable, Sendable, Equatable {
    public static let clientDataDomain = Data("darkbloom.sovereign.posture.v1\0".utf8)

    public enum BindingMethod: String, Codable, Sendable, Equatable {
        case appAttestAssertion = "app_attest_assertion"
        case secureEnclaveP256 = "ecdsa-p256-se"
        case ed25519 = "ed25519"
    }

    /// Exact UTF-8 JSON bytes of `SovereignPostureVector` (base64-encoded).
    public let postureB64: String
    /// Per-connection/challenge nonce bound into `clientDataHash`.
    public let coordinatorNonce: String?
    /// Lowercase hex of length-prefixed `clientDataHash`.
    public let clientDataHashHex: String
    /// Hardware/cryptographic binding method (`app_attest_assertion`, `ecdsa-p256-se`, or `ed25519`).
    public let bindingMethod: BindingMethod
    /// App Attest key ID (when `bindingMethod == .appAttestAssertion`).
    public let appAttestKeyID: String?
    /// Base64 public key (when `bindingMethod == .secureEnclaveP256` or `.ed25519`).
    public let publicKey: String?
    /// Base64 App Attest CBOR assertion or ECDSA/Ed25519 signature over `clientDataHash`.
    public let assertionB64: String

    enum CodingKeys: String, CodingKey {
        case postureB64 = "posture_b64"
        case coordinatorNonce = "coordinator_nonce"
        case clientDataHashHex = "client_data_hash_hex"
        case bindingMethod = "binding_method"
        case appAttestKeyID = "app_attest_key_id"
        case publicKey = "public_key"
        case assertionB64 = "assertion_b64"
    }

    public init(
        postureB64: String,
        coordinatorNonce: String?,
        clientDataHashHex: String,
        bindingMethod: BindingMethod,
        appAttestKeyID: String? = nil,
        publicKey: String? = nil,
        assertionB64: String
    ) {
        self.postureB64 = postureB64
        self.coordinatorNonce = coordinatorNonce
        self.clientDataHashHex = clientDataHashHex
        self.bindingMethod = bindingMethod
        self.appAttestKeyID = appAttestKeyID
        self.publicKey = publicKey
        self.assertionB64 = assertionB64
    }

    /// Exact cross-repo length-prefixed digest:
    /// `SHA256("darkbloom.sovereign.posture.v1\0" || be32(len(posture_bytes)) || posture_bytes || be32(len(nonce)) || nonce)`
    public static func clientDataHash(postureBytes: Data, coordinatorNonce: String?) throws -> Data {
        let nonceBytes = Data((coordinatorNonce ?? "").utf8)
        guard !nonceBytes.isEmpty, !postureBytes.isEmpty,
              UInt32(exactly: postureBytes.count) != nil, UInt32(exactly: nonceBytes.count) != nil
        else { throw CocoaError(.coderInvalidValue) }
        var hasher = SHA256()
        hasher.update(data: clientDataDomain)
        var postureLenBE = UInt32(postureBytes.count).bigEndian
        withUnsafeBytes(of: &postureLenBE) { hasher.update(bufferPointer: $0) }
        hasher.update(data: postureBytes)
        var nonceLenBE = UInt32(nonceBytes.count).bigEndian
        withUnsafeBytes(of: &nonceLenBE) { hasher.update(bufferPointer: $0) }
        hasher.update(data: nonceBytes)
        return Data(hasher.finalize())
    }
}
