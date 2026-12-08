// Copyright © 2026 Eigen Labs.
import Foundation

/// `DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE`: which passes of Only me's lifecycle loop
/// (`StandaloneServer.startLifecycleControl`) write its two files.
///
/// The loop reads its mailbox every 250 ms and, by default, rewrites the mailbox
/// status and the daemon state file on every pass. At idle neither changes except
/// the state's `writtenAt`, yet that is 8 atomic file writes and 4 fsyncs a second:
/// about 60 % of an idle provider's remaining CPU (sd2, 1.7 % of a core).
///
/// With an on word the loop still reads the mailbox every 250 ms, so a stop or
/// restart starts as quickly as before. It writes the status when it changes and
/// the state when anything but `writtenAt` changes, and each at least every
/// `refreshSeconds`. The tightest reader of the state's age allows 10 s
/// (`KVBackendPosture.staleAfterSeconds`, the floor); the others allow 90 s
/// (`DaemonState.isStale`), so 2 s keeps every reader fresh. Off by default.
struct LifecycleStateWriteGate {
    static let environmentKey = "DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE"
    static let refreshSeconds: Double = 2
    private static let onWords: Set<String> = ["1", "on", "true", "yes"]

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey] else { return false }
        return onWords.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    let enabled: Bool
    private var lastStatus: (value: ProviderDrainStatus, at: Double)?
    private var lastState: DaemonState?

    init(enabled: Bool) { self.enabled = enabled }

    /// Whether to write `status` at `now` (epoch seconds). A true answer counts
    /// it as written; call `statusWriteFailed()` if the write then fails.
    mutating func shouldWrite(_ status: ProviderDrainStatus, now: Double) -> Bool {
        guard enabled else { return true }
        if let last = lastStatus, last.value == status, Self.isFresh(now: now, since: last.at) { return false }
        lastStatus = (status, now)
        return true
    }

    /// The next pass writes the status whatever it is.
    mutating func statusWriteFailed() { lastStatus = nil }

    /// Whether to write `state`, timed by its own `writtenAt`. A true answer
    /// counts it as written.
    mutating func shouldWrite(_ state: DaemonState) -> Bool {
        guard enabled else { return true }
        if let last = lastState, Self.isFresh(now: state.writtenAt, since: last.writtenAt) {
            var unchanged = state
            unchanged.writtenAt = last.writtenAt
            if unchanged == last { return false }
        }
        lastState = state
        return true
    }

    /// Within the refresh period, on a clock that has not gone backwards.
    private static func isFresh(now: Double, since: Double) -> Bool {
        now >= since && now - since < refreshSeconds
    }
}
