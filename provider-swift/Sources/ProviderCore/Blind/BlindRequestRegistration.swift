import Foundation

/// What a provider that serves blind requests registers: the protocol version
/// and the coordinator request-signing keys it pins. The keys come from the
/// build (`CoordinatorRequestSigningKeys`), never from the connection; the
/// registration's `request_signing` is the verifier's
/// (`CoordinatorRequestVerifier.registration`).
public struct BlindRequestRegistration: Sendable {
    public let protocolVersion = BlindSignedTerms.currentVersion
    public let pins: [CoordinatorRequestSigningPin]

    public init(pins: [CoordinatorRequestSigningPin]) {
        self.pins = pins
    }
}
