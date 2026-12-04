/// The coordinator request-signing keys each build pins, and whether it
/// refuses an inference request that carries no signature
/// (`CoordinatorRequestVerifier`, `docs/reference/protocol-messages.md#signed_request`).
///
/// A pin is the base64 of a raw 32-byte Ed25519 public key and its expiry in
/// Unix milliseconds; its key id is the RFC 7638 thumbprint
/// (`CoordinatorRequestJWS.keyID`). A build pins its environment's current
/// key and the next one, each for twelve months, and only after a second
/// person has checked the public key. No environment has a key yet, so every
/// build pins none and serves every request unchecked.
///
/// `requireSignature` stays off in every environment until each coordinator
/// that dispatches to it signs with a key the build pins. Production also
/// keeps it off until its coordinators leave the combined internet-facing
/// process (the request signature section of the platform's
/// `docs/architecture/security/encryption.md`): until then a production build
/// only checks a signature that is present.
enum CoordinatorRequestSigningKeys {
    struct Policy: Sendable {
        var pins: [(publicKey: String, expiresAtMs: Int64)]
        var requireSignature: Bool
    }

    static func policy(for environment: BuildEnvironment) -> Policy {
        switch environment {
        case .prod: Policy(pins: [], requireSignature: false)
        case .dev: Policy(pins: [], requireSignature: false)
        case .staging: Policy(pins: [], requireSignature: false)
        }
    }

    /// The pins of `environment`; a malformed key is dropped.
    static func pins(for environment: BuildEnvironment) -> [CoordinatorRequestSigningPin] {
        policy(for: environment).pins.compactMap {
            CoordinatorRequestSigningPin(base64PublicKey: $0.publicKey, expiresAtMs: $0.expiresAtMs)
        }
    }
}
