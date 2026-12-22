import Foundation
import Network
import Security

/// The coordinator host and certificate authority keys a build accepts for its
/// coordinator connections.
///
/// Every TLS connection to the coordinator is checked during its handshake:
/// the provider WebSocket (`CoordinatorClient.connectionParameters`) and the
/// HTTP API, release check included (`CoordinatorURLSession`). A connection
/// passes when
/// 1. the system's trust evaluation for the URL's host accepts it;
/// 2. the URL's host is the build's coordinator host; and
/// 3. the presented chain reaches one of `CoordinatorPinnedAuthorities` through
///    signatures this process verifies itself (`CoordinatorCertificatePath`),
///    so neither a root added to the system's trust settings nor another
///    answer from the trust service satisfies it.
///
/// A release build (`ServiceLaunchCheck.enforcedInThisBuild`) refuses a
/// connection that fails 2 or 3. A debug build logs the difference and
/// continues, as every build did before. The last result is kept for the
/// daemon state and `doctor` (`outcomes`).
public enum CoordinatorServerPin {
    public struct Pin: Sendable {
        /// Host name of the build's coordinator (`normalizedHost`).
        public var host: String
        var authorities: [SubjectPublicKey]
    }

    enum Difference: Sendable, Hashable {
        case host
        case certificateKey
    }

    /// What a connection's comparison found, as heartbeats report it
    /// (`coordinator_connection_check`).
    enum Report: String, Sendable, Equatable {
        case matches
        case hostDiffers = "host_differs"
        case certificateDiffers = "certificate_differs"
        case hostAndCertificateDiffer = "host_and_certificate_differ"

        init(_ differences: [Difference]) {
            switch (differences.contains(.host), differences.contains(.certificateKey)) {
            case (false, false): self = .matches
            case (true, false): self = .hostDiffers
            case (false, true): self = .certificateDiffers
            case (true, true): self = .hostAndCertificateDiffer
            }
        }
    }

    /// One connection's report, empty until its handshake is checked. Each
    /// connection gets its own, so a late result never lands on the next one.
    final class ConnectionReport: @unchecked Sendable {
        private let lock = NSLock()
        private var report: Report?
        private var host: String?

        var value: Report? { lock.withLock { report } }

        /// The coordinator host this connection's TLS handshake authenticated
        /// (`normalizedHost`), or nil while no handshake has been accepted that
        /// matched the build's pin: a connection without TLS never has one,
        /// and neither has a handshake that a build which does not enforce the
        /// pin accepted for another host or another authority. App Attest
        /// signs it as the coordinator peer (`AppAttestStatus.coordinatorPeer`),
        /// which the coordinator requires to be one of its own hosts.
        var authenticatedHost: String? { lock.withLock { host } }

        func record(_ report: Report, authenticatedHost: String? = nil) {
            lock.withLock { self.report = report; self.host = authenticatedHost }
        }
    }

    /// One handshake's checks.
    struct Evaluation: Sendable, Equatable {
        var systemAccepted: Bool
        var hostDiffers: Bool
        /// Nil when the chain reaches a pinned key.
        var finding: CoordinatorCertificatePath.Finding?

        var differences: [Difference] {
            (hostDiffers ? [.host] : []) + (systemAccepted && finding == nil ? [] : [.certificateKey])
        }

        func accepts(enforcing: Bool) -> Bool { systemAccepted && (!enforcing || differences.isEmpty) }

        /// The fixed word for why a connection is refused (`DaemonState`,
        /// `doctor`); nil when nothing differs and the system accepts it.
        var refusalReason: String? {
            if hostDiffers { return CoordinatorServerPin.hostNotPinned }
            if !systemAccepted { return CoordinatorServerPin.systemTrustRefused }
            return finding?.rawValue
        }
    }

    /// The refusal reasons the pin itself names; the others are
    /// `CoordinatorCertificatePath.Finding` raw values.
    static let hostNotPinned = "host_not_pinned"
    static let systemTrustRefused = "system_trust_refused"

    /// Release builds refuse a connection the pin does not accept; debug
    /// builds (tests, development) log it and continue.
    public static var enforcedInThisBuild: Bool { ServiceLaunchCheck.enforcedInThisBuild }

    public static func pin(for environment: BuildEnvironment = .current) -> Pin {
        Pin(host: normalizedHost(URL(string: environment.coordinatorWebSocketURL)),
            authorities: CoordinatorPinnedAuthorities.all.map(\.key))
    }

    /// The URL's host in lowercase without a trailing dot, or "" without one.
    public static func normalizedHost(_ url: URL?) -> String { normalizedHost(url?.host ?? "") }

    public static func normalizedHost(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// Checks a handshake's `trust` for `host`. `presented` is the chain the
    /// peer sent (DER, leaf first) when the TLS stack offers it; otherwise the
    /// system's chain supplies the issuers, which only verified signatures
    /// connect (`CoordinatorCertificatePath`). The leaf is always the one
    /// whose key the handshake proved: `SecTrustCopyKey` reads the input leaf
    /// in this process (Security `SecTrust.c`).
    static func evaluate(_ trust: SecTrust, host: String, presented: [Data]?, pin: Pin,
                         at date: Date? = nil) -> Evaluation {
        let peerKey = SecTrustCopyKey(trust).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? }
        if let date { SecTrustSetVerifyDate(trust, date as CFDate) }
        let systemAccepted = SecTrustEvaluateWithError(trust, nil)
        let certificates = presented ?? ((SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? [])
            .map { SecCertificateCopyData($0) as Data }
        let host = normalizedHost(host)
        let finding = peerKey.map {
            CoordinatorCertificatePath.check(certificates: certificates, peerKey: $0, host: host,
                                             authorities: pin.authorities, at: date ?? Date())
        } ?? .unreadable
        return Evaluation(systemAccepted: systemAccepted, hostDiffers: host != pin.host, finding: finding)
    }

    /// Records, logs and decides one handshake: true to accept it.
    static func conclude(_ evaluation: Evaluation, host: String, enforcing: Bool, logger: ProviderLogger,
                         report: ConnectionReport? = nil, now: Date = Date(),
                         alreadyLogged: LoggedDifferences = logged, outcomes: Outcomes = outcomes) -> Bool {
        let accepted = evaluation.accepts(enforcing: enforcing)
        let authenticated = normalizedHost(host)
        // The peer is the pinned host over a pinned authority, whether or not
        // this build refuses other handshakes: a development build that only
        // logs a difference must not sign the host it accepted anyway.
        let pinned = accepted && evaluation.accepts(enforcing: true) && !authenticated.isEmpty
        report?.record(Report(evaluation.differences), authenticatedHost: pinned ? authenticated : nil)
        log(evaluation.differences, host: host, enforcing: enforcing, reason: evaluation.refusalReason,
            logger: logger, alreadyLogged: alreadyLogged)
        outcomes.record(Outcome(host: normalizedHost(host), accepted: accepted, reason: evaluation.refusalReason,
                                enforced: enforcing, at: now.timeIntervalSince1970))
        return accepted
    }

    /// One coordinator handshake's result, as `status` and `doctor` show it.
    public struct Outcome: Sendable, Equatable {
        public var host: String
        public var accepted: Bool
        /// `Evaluation.refusalReason`: what differs, whether or not it was refused.
        public var reason: String?
        /// Whether this build refuses a difference.
        public var enforced: Bool
        /// Epoch seconds.
        public var at: Double

        public init(host: String, accepted: Bool, reason: String?, enforced: Bool, at: Double) {
            self.host = host
            self.accepted = accepted
            self.reason = reason
            self.enforced = enforced
            self.at = at
        }
    }

    /// The last coordinator handshake of this process.
    public final class Outcomes: @unchecked Sendable {
        private let lock = NSLock()
        private var last: Outcome?

        public var latest: Outcome? { lock.withLock { last } }

        func record(_ outcome: Outcome) { lock.withLock { last = outcome } }
    }

    public static let outcomes = Outcomes()

    /// The kinds of difference a process has logged. A provider that
    /// reconnects to the same coordinator would otherwise repeat them.
    final class LoggedDifferences: @unchecked Sendable {
        private let lock = NSLock()
        private var logged: Set<Difference> = []

        /// True the first time `difference` is offered.
        func isFirst(_ difference: Difference) -> Bool { lock.withLock { logged.insert(difference).inserted } }
    }

    static let logged = LoggedDifferences()

    /// Logs each difference whose kind `alreadyLogged` has not seen: a public
    /// warning that says whether the connection is refused, then the host and
    /// the reason as a private line.
    static func log(_ differences: [Difference], host: String, enforcing: Bool, reason: String?,
                    logger: ProviderLogger, alreadyLogged: LoggedDifferences = logged) {
        for difference in differences where alreadyLogged.isFirst(difference) {
            switch (difference, enforcing) {
            case (.host, false): logger.warning(.coordinatorHostNotPinned)
            case (.host, true): logger.warning(.coordinatorHostRefused)
            case (.certificateKey, false): logger.warning(.coordinatorCertificateNotPinned)
            case (.certificateKey, true): logger.warning(.coordinatorCertificateRefused)
            }
            logger.warning("coordinator connection to \(normalizedHost(host)): \(difference) differs from the build's pin"
                + (reason.map { " (\($0))" } ?? ""))
        }
    }

    static let logger = ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "coordinator-pin")

    /// One handshake check at a time, off the connection's queue.
    private static let queue = DispatchQueue(label: "darkbloom.coordinator.server-pin", qos: .userInitiated)

    /// TLS options for a `wss://` or `https://` coordinator connection to
    /// `url` that check the pin during the handshake and record the result in
    /// `report`.
    static func tlsOptions(for url: URL, report: ConnectionReport, logger: ProviderLogger = logger,
                           enforcing: Bool = enforcedInThisBuild,
                           environment: BuildEnvironment = .current) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let expected = pin(for: environment)
        let host = normalizedHost(url)
        // Every connection runs a full handshake: a resumed session presents
        // no certificate, so it would skip the check below and leave the
        // connection's report without an authenticated host.
        sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { metadata, trust, complete in
            var presented: [Data] = []
            _ = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
                presented.append(SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data)
            }
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            // The system's evaluation names the URL's host itself rather than
            // relying on the policy the TLS stack set.
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
            let evaluation = evaluate(trust, host: host, presented: presented, pin: expected)
            complete(conclude(evaluation, host: host, enforcing: enforcing, logger: logger, report: report))
        }, queue)
        return options
    }

    /// The URLSession answer to a server-trust challenge: the pin decides for
    /// the build's coordinator host, and the system as usual for any other
    /// host (a release archive is checked against the hashes the pinned
    /// release check returned).
    static func handle(_ challenge: URLAuthenticationChallenge, enforcing: Bool = enforcedInThisBuild,
                       environment: BuildEnvironment = .current)
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        let expected = pin(for: environment)
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              normalizedHost(space.host) == expected.host else { return (.performDefaultHandling, nil) }
        let evaluation = evaluate(trust, host: space.host, presented: nil, pin: expected)
        return conclude(evaluation, host: space.host, enforcing: enforcing, logger: logger)
            ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }
}
