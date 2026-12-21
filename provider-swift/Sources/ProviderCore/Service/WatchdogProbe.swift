/// "Is the provider loaded / up?" for the watchdog.
///
/// `loaded` = launchd has the job registered (false ⇒ stopped/uninstalled).
/// `running` = the process is alive, from `launchctl print` (`state = running`
/// or a live `pid`), with a *fresh* daemon-state file as a fallback. The
/// fallback can only ADD liveness, never remove it, so it can't cause a false
/// restart. launchd reports a live pid even during a slow cold model load, so a
/// busy provider never reads as down.

import Foundation

public enum WatchdogProbe {

    public struct ProviderLiveness: Sendable, Equatable {
        public let loaded: Bool
        public let running: Bool
        public init(loaded: Bool, running: Bool) {
            self.loaded = loaded
            self.running = running
        }
    }

    public static func probeProvider(now: Double = Date().timeIntervalSince1970) -> ProviderLiveness {
        let result = LaunchctlControl.printOutput(label: LaunchAgent.label)
        let loaded = result.succeeded
        var running = loaded && parseRunning(result.stdout)
        if !running,
           let state = DaemonStateFile.read(),
           !state.isStale(now: now),
           recordBelongsToLiveProcess(state) {
            running = true
        }
        return ProviderLiveness(loaded: loaded, running: running)
    }

    /// A live launchd process becomes inactive only when a daemon-state record
    /// attributable to that still-live PID has gone stale. No state (normal
    /// during initial model preload) or a state record from a dead prior PID
    /// does not override launchd liveness.
    public static func providerActive(
        processRunning: Bool,
        daemonState: DaemonState?,
        now: Double,
        launchSnapshotProcess: ProcessIdentity? = nil,
        processAlive: (Int32) -> Bool = daemonProcessAlive,
        readIdentity: (Int32) -> ProcessIdentity? = ProcessIdentity.read
    ) -> Bool {
        guard processRunning else { return false }
        guard let daemonState else { return true }
        if let launchSnapshotProcess {
            guard daemonState.pid == launchSnapshotProcess.pid,
                daemonState.processIdentity == launchSnapshotProcess,
                readIdentity(launchSnapshotProcess.pid) == launchSnapshotProcess
            else { return true }
        } else {
            guard recordBelongsToLiveProcess(daemonState, processAlive: processAlive, readIdentity: readIdentity)
            else { return true }
        }
        return !daemonState.isStale(now: now)
    }

    /// Whether a daemon-state record is attributable to a currently-live
    /// process. With a recorded kernel identity the live process at that PID
    /// must have the SAME start time — a PID the kernel has since reused
    /// belongs to an unrelated process, so the record came from a DEAD
    /// provider and must not demote (or add) liveness. Records written before
    /// `ProcessIdentity` existed keep the PID-alive check.
    static func recordBelongsToLiveProcess(
        _ state: DaemonState,
        processAlive: (Int32) -> Bool = daemonProcessAlive,
        readIdentity: (Int32) -> ProcessIdentity? = ProcessIdentity.read
    ) -> Bool {
        if let recorded = state.processIdentity {
            guard let live = readIdentity(recorded.pid), live == recorded else {
                return false
            }
            return true
        }
        return processAlive(state.pid)
    }

    /// The provider's process identity for stale-lock-owner attribution.
    /// Launchd's kernel-backed identity takes precedence. When launchd supplies
    /// no process, require the recorded identity to match the live kernel start
    /// time before attributing a lock to the provider.
    public static func providerIdentity(
        daemonState: DaemonState?,
        launchSnapshotProcess: ProcessIdentity?,
        readIdentity: (Int32) -> ProcessIdentity? = ProcessIdentity.read
    ) -> ProcessIdentity? {
        if let launchSnapshotProcess { return launchSnapshotProcess }
        if let recorded = daemonState?.processIdentity,
           let live = readIdentity(recorded.pid),
           live == recorded {
            return live
        }
        return nil
    }

    /// Parse `launchctl print` for a live process: `state = running` or a
    /// non-zero `pid` (and not `state = not running`). Pure, for testing.
    static func parseRunning(_ output: String) -> Bool {
        let lower = output.lowercased()
        if lower.range(of: #"state\s*=\s*running"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\bpid\s*=\s*[1-9][0-9]*"#, options: .regularExpression) != nil { return true }
        return false
    }
}
