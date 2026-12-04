import Foundation

/// What a provider build requires of the coordinator's signature
/// (`signed_request`, `CoordinatorRequestJWS`) on an ordinary
/// `inference_request`. A blind request is checked by its own terms
/// (`BlindFrameCheck`), never here.
///
/// With no pin, `signed_request` is ignored and every request is served as
/// before. With a pin, a request that carries a signature is served only if
/// it verifies, and then only with the values it signs. `requireSignature`
/// also refuses a request that carries none. The pins and the requirement
/// come from the build (`pinned(for:)`), never from the connection.
public struct CoordinatorRequestVerifier: Sendable {
    /// What happens to one request.
    public enum Outcome: Sendable, Equatable {
        /// Served with the frame's own values: the build pins no key, or the
        /// request carries no signature and the build does not require one.
        case unsigned
        /// Served with the signed payload's values
        /// (`CoordinatorMessage.InferenceRequest.signed(by:)`).
        case verified(CoordinatorRequestJWS.Verified)
        /// Answered `signature_refused` with this reason, and its reservation released.
        case refused(CoordinatorRequestJWS.Refusal)
        /// The same signed bytes again, or a request id already served in its
        /// window: no answer at all, which would end the copy being served.
        case duplicate
    }

    public let pins: [CoordinatorRequestSigningPin]
    /// Refuses an unsigned request. Never true without a pin.
    public let requireSignature: Bool

    public init(pins: [CoordinatorRequestSigningPin], requireSignature: Bool) {
        self.pins = pins
        self.requireSignature = requireSignature && !pins.isEmpty
    }

    /// Verifies nothing and serves every request: builds and tests without a pin.
    public static let none = CoordinatorRequestVerifier(pins: [], requireSignature: false)

    /// False when the build pins no key: every request is served unchecked.
    public var checksRequests: Bool { !pins.isEmpty }

    /// The verifier compiled into this build for its coordinator.
    public static func pinned(for environment: BuildEnvironment = .current) -> CoordinatorRequestVerifier {
        CoordinatorRequestVerifier(
            pins: CoordinatorRequestSigningKeys.pins(for: environment),
            requireSignature: CoordinatorRequestSigningKeys.policy(for: environment).requireSignature)
    }

    /// `register.request_signing`: the pins that have not expired at `now`,
    /// whether this build requires a signature, and its measured clock skew.
    /// Nil for a build that pins no key, or whose pins have all expired and
    /// that requires none. A build that requires signatures registers even
    /// with every pin expired, so the coordinator's signing gate keeps work
    /// away from it rather than sending requests it would refuse.
    public func registration(now: Date, clockSkewMs: Int64) -> ProviderRequestSigning? {
        let live = ProviderRequestSigning(pins: pins, now: now)
        guard live != nil || requireSignature else { return nil }
        return ProviderRequestSigning(
            keys: live?.keys ?? [], requireSignature: requireSignature, clockSkewMs: clockSkewMs)
    }

    /// Checks an ordinary request's `signedRequest` for a provider whose
    /// sealing key is `recipientPublicKey`, the body sealed by
    /// `senderPublicKey` as `ciphertext`. A verified request is recorded in
    /// `served` so it is served once, and every signature that verified,
    /// fresh or not, measures `skew`.
    func check(
        _ signedRequest: String?, requestID: String, serviceReservationID: String?,
        recipientPublicKey: Data?, senderPublicKey: Data, ciphertext: Data, now: Date,
        served: inout CoordinatorServedRequests, skew: inout RequestSigningClockSkew
    ) -> Outcome {
        guard checksRequests else { return .unsigned }
        guard let signedRequest, !signedRequest.isEmpty else {
            return requireSignature ? .refused(.missingSignature) : .unsigned
        }
        guard let recipientPublicKey, recipientPublicKey.count == 32 else { return .refused(.wrongRecipient) }
        let checked = CoordinatorRequestJWS.check(
            signedRequest, pins: pins, requestID: requestID, serviceReservationID: serviceReservationID,
            recipientPublicKey: recipientPublicKey, senderPublicKey: senderPublicKey,
            ciphertext: ciphertext, now: now)
        if let issuedAtMs = checked.signedIssuedAtMs { skew.record(issuedAtMs: issuedAtMs, receivedAt: now) }
        let verified: CoordinatorRequestJWS.Verified
        switch checked.result {
        case .failure(let refusal): return .refused(refusal)
        case .success(let signature): verified = signature
        }
        // A signature over blind terms covers a blind request only.
        guard !verified.payload.hasBlindMember else { return .refused(.badPayload) }
        switch served.admitSignedRequest(verified, now: now) {
        case .admitted: return .verified(verified)
        case .duplicate: return .duplicate
        case .full: return .refused(.replaySetFull)
        }
    }
}

/// `register.request_signing.clock_skew_ms`: this Mac's wall clock minus the
/// signing coordinator's, in milliseconds, positive when the Mac is ahead. It
/// is taken when a request whose signature verified arrives, as the Mac's
/// clock minus that request's `issued_at_ms`, and is 0 until one has. The
/// coordinator reads it once per connection, at registration, and keeps no
/// requiring Mac whose registered skew is `stopMs` or more either way.
public struct RequestSigningClockSkew: Sendable, Equatable {
    /// The coordinator's stop, 30 s inside the 300 s window (`protocol.RequestSigningSkewStop`).
    public static let stopMs: Int64 = 270_000

    /// The latest measurement.
    public private(set) var latestMs: Int64 = 0
    /// The value the current connection registered.
    public private(set) var registeredMs: Int64 = 0
    private var reregistrationAsked = false

    public init() {}

    mutating func record(issuedAtMs: Int64, receivedAt now: Date) {
        latestMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down)) - issuedAtMs
    }

    /// Records that a registration carried `latestMs`.
    mutating func noteRegistered() {
        registeredMs = latestMs
        reregistrationAsked = false
    }

    /// True once per registration, when the latest measurement has crossed
    /// the stop since it (`crossedStopSinceRegistration`).
    mutating func takeReregistration() -> Bool {
        guard !reregistrationAsked, crossedStopSinceRegistration else { return false }
        reregistrationAsked = true
        return true
    }

    /// Whether the latest measurement is on the other side of the stop from
    /// the registered one: the coordinator's gate would decide otherwise, so
    /// a build that requires signatures registers again.
    public var crossedStopSinceRegistration: Bool {
        Self.atStop(latestMs) != Self.atStop(registeredMs)
    }

    static func atStop(_ skewMs: Int64) -> Bool { skewMs >= stopMs || skewMs <= -stopMs }
}
