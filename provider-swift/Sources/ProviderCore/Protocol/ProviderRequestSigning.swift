import Foundation

/// `register.request_signing`: the coordinator request-signing keys this build
/// pins, whether it refuses an unsigned request, and its clock skew, so the
/// coordinator signs the requests it sends here and keeps work away when it
/// cannot (`CoordinatorRequestVerifier.registration`). A hint only: a peer
/// that changes it can only cause refusals. Mirrors `ProviderRequestSigning`
/// (Go); `require_signature` and `clock_skew_ms` are omitted when false and 0.
public struct ProviderRequestSigning: Codable, Sendable, Equatable {
    public struct Pin: Codable, Sendable, Equatable {
        public let keyID: String
        public let expiresAtMs: Int64

        public init(keyID: String, expiresAtMs: Int64) {
            self.keyID = keyID
            self.expiresAtMs = expiresAtMs
        }

        enum CodingKeys: String, CodingKey {
            case keyID = "kid"
            case expiresAtMs = "expires_at_ms"
        }
    }

    /// The pins that have not expired by this Mac's clock.
    public let keys: [Pin]
    /// The build refuses a request that carries no signature.
    public let requireSignature: Bool
    /// `RequestSigningClockSkew.latestMs`: 0 until a signature verified.
    public let clockSkewMs: Int64

    public init(keys: [Pin], requireSignature: Bool = false, clockSkewMs: Int64 = 0) {
        self.keys = keys
        self.requireSignature = requireSignature
        self.clockSkewMs = clockSkewMs
    }

    /// The registration of `pins`, without those expired at `now`; nil when none is left.
    public init?(pins: [CoordinatorRequestSigningPin], now: Date) {
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        let live = pins.filter { $0.expiresAtMs > nowMs }.map { Pin(keyID: $0.keyID, expiresAtMs: $0.expiresAtMs) }
        guard !live.isEmpty else { return nil }
        self.init(keys: live)
    }

    enum CodingKeys: String, CodingKey {
        case keys
        case requireSignature = "require_signature"
        case clockSkewMs = "clock_skew_ms"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keys = try container.decodeIfPresent([Pin].self, forKey: .keys) ?? []
        requireSignature = try container.decodeIfPresent(Bool.self, forKey: .requireSignature) ?? false
        clockSkewMs = try container.decodeIfPresent(Int64.self, forKey: .clockSkewMs) ?? 0
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keys, forKey: .keys)
        if requireSignature { try container.encode(true, forKey: .requireSignature) }
        if clockSkewMs != 0 { try container.encode(clockSkewMs, forKey: .clockSkewMs) }
    }
}
