import Foundation

/// A cluster member's report, on every heartbeat (`cluster_session`), of the
/// coordinator-formed native session its owner currently runs and how that
/// session's data plane is protected (S16). Mirrors the coordinator's
/// `protocol.ClusterSessionStatus`. It grants nothing by itself: the
/// coordinator lets a cluster serve public requests only while every member
/// reports the cluster's current session with both properties.
///
/// Both properties are what this member's own worker observed and published
/// in its readiness: `encryptedDataPlane` when every transfer with its peer is
/// an authenticated, encrypted record under keys derived for this session
/// (rekeyed inside the record limits), `peerVerified` when it checked its
/// peer's hello against the identity it pins before deriving any key. Until
/// the worker is ready, and on a session whose data plane is not keyed, both
/// are false. A member omits the report while it runs no owner.
public struct ClusterSessionStatus: Codable, Sendable, Equatable {
    /// Lowercase hex of the session's 16-byte epoch, as its frames name it.
    public let epoch: String
    /// The session's membership generation, positive.
    public let generation: UInt64
    public let encryptedDataPlane: Bool
    public let peerVerified: Bool
    /// Lowercase 64-hex SHA-256 digest of the confirmed inter-Mac data-plane
    /// handshake transcript (`ClusterDataPlaneReceipt.transcriptHex`). Only set
    /// while `encryptedDataPlane && peerVerified`; omitted otherwise.
    public let dataPlaneTranscriptSHA256: String?
    /// Lowercase 64-hex SHA-256 CodeDirectory digest of this rank's verified
    /// `darkbloom-cluster-worker` helper executable. Only set once the worker
    /// is ready with an encrypted, peer-verified data plane; omitted otherwise.
    public let helperCodeDirectorySHA256: String?

    public init(
        epoch: String,
        generation: UInt64,
        encryptedDataPlane: Bool,
        peerVerified: Bool,
        dataPlaneTranscriptSHA256: String? = nil,
        helperCodeDirectorySHA256: String? = nil
    ) {
        self.epoch = epoch
        self.generation = generation
        self.encryptedDataPlane = encryptedDataPlane
        // A verified peer and its ACI commitments are only meaningful on an encrypted data plane.
        let verified = encryptedDataPlane && peerVerified
        self.peerVerified = verified
        self.dataPlaneTranscriptSHA256 = verified ? dataPlaneTranscriptSHA256 : nil
        self.helperCodeDirectorySHA256 = verified ? helperCodeDirectorySHA256 : nil
    }

    enum CodingKeys: String, CodingKey {
        case epoch, generation
        case encryptedDataPlane = "encrypted_data_plane"
        case peerVerified = "peer_verified"
        case dataPlaneTranscriptSHA256 = "data_plane_transcript_sha256"
        case helperCodeDirectorySHA256 = "helper_code_directory_sha256"
    }

    /// Returns `value` when it is a nonzero 32-byte lowercase hex SHA-256 digest,
    /// or `nil` otherwise so an invalid optional ACI commitment never drops the
    /// base `cluster_session` payload (ACI still fails closed when omitted).
    public static func validDigestOrNil(_ value: String?) -> String? {
        guard let value, isNonZeroLowerHex(value, bytes: 32) else { return nil }
        return value
    }

    /// Whether this names a session the way its frames do: a nonzero 16-byte
    /// epoch in lowercase hex, a positive generation, and valid nonzero 32-byte
    /// lowercase hex digests for any optional commitment fields present.
    public var isValid: Bool {
        Self.isNonZeroLowerHex(epoch, bytes: 16)
            && generation > 0
            && dataPlaneTranscriptSHA256.map { Self.isNonZeroLowerHex($0, bytes: 32) } ?? true
            && helperCodeDirectorySHA256.map { Self.isNonZeroLowerHex($0, bytes: 32) } ?? true
    }

    private static func isNonZeroLowerHex(_ value: String, bytes: Int) -> Bool {
        value.utf8.count == bytes * 2
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && value.utf8.contains { $0 != 48 }
    }
}
