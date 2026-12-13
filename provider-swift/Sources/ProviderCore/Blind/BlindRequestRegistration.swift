import Foundation

/// What a provider that serves blind requests registers: the protocol version
/// and the coordinator request-signing keys it pins. The keys come from the
/// build (`pinnedKeys(for:)`), never from the connection.
public struct BlindRequestRegistration: Sendable {
    public let protocolVersion = BlindSignedTerms.currentVersion
    public let pins: [CoordinatorRequestSigningPin]

    public init(pins: [CoordinatorRequestSigningPin]) {
        self.pins = pins
    }

    /// The coordinator request-signing keys each build pins for blind
    /// requests: base64 of a raw 32-byte Ed25519 public key and the pin's
    /// expiry, Unix milliseconds. A build that pins none serves no blind
    /// request.
    static func pinnedKeys(for environment: BuildEnvironment) -> [CoordinatorRequestSigningPin] {
        let keys: [(publicKey: String, expiresAtMs: Int64)]
        switch environment {
        case .prod, .dev, .staging: keys = []
        // The pen-test coordinators' own request-signing key (David,
        // 2026-12-12: "Pin a pen-test key first"), made by the key ceremony of
        // docs/operations/provider-release.md ("Pen-test request signing"),
        // valid to the end of the test window (2027-03-31T00:00:00Z).
        // PLACEHOLDER-PENTEST-REQUEST-SIGNING-KEY: empty until that ceremony.
        // BuildEnvironment.swift refuses to compile a pen-test build until the
        // public key is here, so no pen-test build ships unpinned.
        case .pentest: keys = []
        }
        return keys.compactMap { CoordinatorRequestSigningPin(base64PublicKey: $0.publicKey, expiresAtMs: $0.expiresAtMs) }
    }
}
