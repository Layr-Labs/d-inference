import CryptoKit
import Foundation

/// The signed requests served within their freshness window, so each is
/// served at most once. An entry leaves once its window has passed.
///
/// A blind request's entries (`admitBlindSignature`, `admitBlindClientNonce`)
/// make room at capacity by dropping the entry nearest expiry. An ordinary
/// signed request's (`admitSignedRequest`) never do: a new request is refused
/// while the set is full, so a flood can never push out the record of a
/// request still inside its window.
public struct CoordinatorServedRequests: Sendable {
    public static let defaultCapacity = 65_536

    /// What `admitSignedRequest` decided.
    public enum Admission: Sendable, Equatable {
        case admitted
        /// The same signed bytes again, or a request id already recorded:
        /// it gets no answer, so the first copy keeps its reservation.
        case duplicate
        /// The set is full: the request is refused `replay_set_full`.
        case full
    }

    private var expiries: [Data: Date] = [:]
    private let capacity: Int
    private var nextPrune: Date = .distantPast

    public init(capacity: Int = defaultCapacity) { self.capacity = capacity }

    public var count: Int { expiries.count }

    /// Records a verified ordinary request until its signature's window ends,
    /// under both its signed bytes and its request id.
    mutating func admitSignedRequest(_ signature: CoordinatorRequestJWS.Verified, now: Date) -> Admission {
        let keys = [signature.signingInputSHA256, Self.requestIDKey(signature.payload.requestID)]
        let expiry = Self.windowEnd(of: signature)
        prune(now: now, force: false)
        if keys.contains(where: { isRecorded($0, now: now) }) { return .duplicate }
        if expiries.count + keys.count > capacity {
            prune(now: now, force: true)
            if expiries.count + keys.count > capacity { return .full }
        }
        for key in keys { expiries[key] = expiry }
        return .admitted
    }

    /// Records a verified blind request's signed bytes until its signature's
    /// window ends; false for the same signed request again, which gets no
    /// answer: the first copy is the one served.
    mutating func admitBlindSignature(_ signature: CoordinatorRequestJWS.Verified, now: Date) -> Bool {
        admit(signature.signingInputSHA256, until: Self.windowEnd(of: signature), now: now)
    }

    /// Records a blind request's client nonce until the client clock window
    /// ends; false for a nonce already served.
    mutating func admitBlindClientNonce(_ terms: BlindSignedTerms, now: Date) -> Bool {
        let sealedAt = Date(timeIntervalSince1970: TimeInterval(terms.clientTs) / 1000)
        return admit(Data(SHA256.hash(data: Data(terms.clientNonce.utf8))),
            until: sealedAt.addingTimeInterval(TimeInterval(BlindBodyCheck.clientClockWindowMs) / 1000), now: now)
    }

    /// Records `digest` until `expiry`; false if it is already recorded and
    /// not yet expired. At capacity the entry nearest expiry leaves first, so
    /// only a blind admission may record through it.
    private mutating func admit(_ digest: Data, until expiry: Date, now: Date) -> Bool {
        if isRecorded(digest, now: now) { return false }
        prune(now: now, force: expiries.count >= capacity)
        if expiries.count >= capacity, let nearest = expiries.min(by: { $0.value < $1.value }) {
            expiries[nearest.key] = nil
        }
        expiries[digest] = expiry
        return true
    }

    private func isRecorded(_ key: Data, now: Date) -> Bool {
        guard let expiry = expiries[key] else { return false }
        return expiry.timeIntervalSince(now) >= 0
    }

    /// Drops expired entries at most once a minute, or now when `force`.
    private mutating func prune(now: Date, force: Bool) {
        guard force || now.timeIntervalSince(nextPrune) >= 0 else { return }
        expiries = expiries.filter { $0.value.timeIntervalSince(now) >= 0 }
        nextPrune = now.addingTimeInterval(60)
    }

    private static func windowEnd(of signature: CoordinatorRequestJWS.Verified) -> Date {
        Date(timeIntervalSince1970: TimeInterval(signature.payload.issuedAtMs + CoordinatorRequestJWS.freshnessMs) / 1000)
    }

    /// A request id's key, apart from every SHA-256 of signed bytes.
    private static func requestIDKey(_ requestID: String) -> Data {
        var input = Data("darkbloom-served-request-id\0".utf8)
        input.append(Data(requestID.utf8))
        return Data(SHA256.hash(data: input))
    }
}
