import Foundation

/// When to re-register a connection the coordinator keeps refusing to route.
/// "Refusing" is the blocked `ServingReadiness` verdict that `status` and
/// `doctor` show, so only current evidence counts: a refusal the coordinator
/// stopped repeating does not.
///
/// A new registration starts a new coordinator verification session. That
/// clears coordinator-side states only a reconnect clears: a verification
/// session that stopped after an unclassified failure, an hourly retry
/// backoff, and a connection that never got a status. It cannot fix a cause
/// outside the connection (an old macOS, a locked keychain, a rejected device
/// login), so attempts are spaced and wait until the provider is idle. The
/// per-process jitter spreads a fleet that lost authorization at once, such
/// as during an Apple or coordinator outage.
///
/// The first re-registration comes 11 minutes plus a per-process 0 ..< 10
/// minute jitter after the refusal began: past the coordinator's own 1-, 5-
/// and 10-minute verification retries, and spread so a fleet that lost
/// authorization at once re-registers at about the old per-second rate.
/// Later ones are at least an hour apart, so a Mac whose cause persists
/// re-registers at most once per hour.
///
/// `DARKBLOOM_UNAUTHORIZED_RECOVERY`: `legacy` (or an off word: `0`, `off`,
/// `false`, `no`) restores the earlier timing (15 minutes plus 0 ..< 15
/// minutes, then 30 minutes doubling to 4 hours). Unset or any other value
/// keeps the timing above. Read once per process.
enum UnauthorizedConnectionRecovery {
    struct Timing: Equatable, Sendable {
        /// Longer than the coordinator's 1-, 5- and 10-minute verification retries.
        let unauthorizedThreshold: TimeInterval
        /// Added once per process to the threshold: 0 ..< this.
        let thresholdJitter: TimeInterval
        let firstRetryInterval: TimeInterval
        let maximumRetryInterval: TimeInterval

        static let standard = Timing(
            unauthorizedThreshold: 11 * 60, thresholdJitter: 10 * 60,
            firstRetryInterval: 3600, maximumRetryInterval: 3600)
        static let legacy = Timing(
            unauthorizedThreshold: 15 * 60, thresholdJitter: 15 * 60,
            firstRetryInterval: 30 * 60, maximumRetryInterval: 4 * 3600)
    }

    static let environmentKey = "DARKBLOOM_UNAUTHORIZED_RECOVERY"

    static func timing(environment: [String: String]) -> Timing {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              ["legacy", "0", "off", "false", "no"].contains(raw) else { return .standard }
        return .legacy
    }

    static let current = timing(environment: ProcessInfo.processInfo.environment)

    static var unauthorizedThreshold: TimeInterval { current.unauthorizedThreshold }
    static var thresholdJitter: TimeInterval { current.thresholdJitter }
    static var firstRetryInterval: TimeInterval { current.firstRetryInterval }
    static var maximumRetryInterval: TimeInterval { current.maximumRetryInterval }

    /// `attempts` counts re-registrations since the connection was last
    /// authorized; the wait between them doubles up to the maximum.
    static func shouldReconnect(
        unauthorizedSince: Double?, lastReconnectAt: Double?, attempts: Int,
        busy: Bool, jitter: TimeInterval = 0, now: Double, timing: Timing = UnauthorizedConnectionRecovery.current
    ) -> Bool {
        guard let unauthorizedSince, !busy,
              now - unauthorizedSince >= timing.unauthorizedThreshold + jitter else { return false }
        if let lastReconnectAt,
           now - lastReconnectAt < retryInterval(afterAttempts: attempts, timing: timing) { return false }
        return true
    }

    static func retryInterval(afterAttempts attempts: Int,
                              timing: Timing = UnauthorizedConnectionRecovery.current) -> TimeInterval {
        let doublings = min(max(attempts - 1, 0), 8)
        return min(timing.firstRetryInterval * pow(2, Double(doublings)), timing.maximumRetryInterval)
    }
}
