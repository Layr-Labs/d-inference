import Foundation

/// What bytes the Secure Enclave identity key signs for a coordinator
/// attestation challenge.
///
/// One key signs the registration attestation, the challenge and the status
/// reply. Under ``purposeLabelled`` each challenge and status signature starts
/// with its own label, so neither can be read as the other or as a
/// registration attestation (a JSON object, which never starts with a label).
///
/// The provider advertises ``advertised`` at registration
/// (`register.attestation_signing_protocol`); a coordinator that verifies
/// labels asks for them in each challenge (`attestation_challenge.signing_protocol`)
/// and then accepts only labelled signatures from this connection. A challenge
/// without the field comes from a coordinator that predates labels and gets the
/// unlabelled bytes it verifies. A value that is not a case here is refused
/// unsigned.
public enum AttestationSigningProtocol: Int, Sendable, Equatable {
    /// `nonce + timestamp` and the canonical status JSON, as before labels.
    case unlabelled = 0
    /// The label, a NUL, then the bytes ``unlabelled`` signs.
    case purposeLabelled = 1

    /// The protocol this provider offers at registration.
    public static let advertised = purposeLabelled

    static let challengeLabel = "darkbloom-attestation-challenge-v1\0"
    static let statusLabel = "darkbloom-attestation-status-v1\0"

    /// The protocol a challenge asks for: absent (an older coordinator) is
    /// ``unlabelled``; a value this provider does not know is `nil`, refused.
    public init?(requested: Int?) {
        self.init(rawValue: requested ?? Self.unlabelled.rawValue)
    }

    func challengeBytes(nonce: String, timestamp: String) -> Data {
        labelled(Self.challengeLabel, Data((nonce + timestamp).utf8))
    }

    func statusBytes(_ canonical: Data) -> Data {
        labelled(Self.statusLabel, canonical)
    }

    private func labelled(_ label: String, _ body: Data) -> Data {
        switch self {
        case .unlabelled: body
        case .purposeLabelled: Data(label.utf8) + body
        }
    }
}
