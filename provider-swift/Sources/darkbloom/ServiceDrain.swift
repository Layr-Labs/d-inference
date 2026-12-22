import ArgumentParser
import Foundation
import ProviderCore

struct DrainOptions: ParsableArguments {
    static let defaultTimeout = 600

    @Option(help: "Seconds to wait for accepted requests and coordinator acknowledgement (0...3600). Timeout leaves the service draining.")
    var timeout: Int = DrainOptions.defaultTimeout
    @Flag(help: "Explicitly permit cancellation and interruption of unfinished requests.")
    var force = false

    mutating func validate() throws {
        guard (0...3600).contains(timeout) else { throw ValidationError("--timeout must be between 0 and 3600 seconds") }
    }
}

/// The CLI never initiates graceful stop with bootout/kickstart. The signed
/// daemon owns admission, accepted requests, terminal delivery and the barrier.
enum ServiceDrain {
    /// The daemon state of single-Mac serving, never of the cluster's part: on a Mac in a two-Mac cluster the cluster
    /// service runs a provider of its own (`start --foreground --cluster-member`) that writes the same state file.
    /// `stop`, `restart` and `start` drain only the provider service (the cluster service would start its part again;
    /// on a Mac in a cluster, `darkbloom stop` without `--solo` stops the pair instead).
    static func soloProviderState(_ state: DaemonState? = DaemonStateFile.read(),
                                  clusterPart: Int32? = ClusterPairSummary.runningPartPID()) -> DaemonState? {
        guard let state, let clusterPart else { return state }
        let writtenByClusterPart = state.pid == clusterPart || state.processIdentity?.pid == clusterPart
        return writtenByClusterPart ? nil : state
    }

    static func prepare(options: DrainOptions, state: DaemonState? = DaemonStateFile.read(),
                        accepts: (ProcessIdentity) -> Bool = { _ in true },
                        withConfigurationChange: (_ setup: () throws -> Void) throws -> Void = { try $0() }) async throws -> SelfUpdater.UpdateSession {
        let updater = SelfUpdater(coordinatorBaseURL: state?.coordinatorUrl ?? BuildEnvironment.current.coordinatorHTTPURL)
        let session = try updater.beginUpdateSession(operation: "provider-lifecycle", timeout: 0)
        do {
            try await drain(options: options, state: state, accepts: accepts, withConfigurationChange: withConfigurationChange)
            return session
        } catch {
            session.release()
            throw error
        }
    }

    /// `prepare`'s drain, for a caller that already holds the update lease and decided under it that the provider
    /// service is to be drained (`darkbloom update --rollback`). `accepts` decides whether a running provider is the
    /// one the caller means to drain; any other is refused before anything changes.
    static func drain(options: DrainOptions,
                      state: DaemonState? = DaemonStateFile.read(),
                      accepts: (ProcessIdentity) -> Bool = { _ in true },
                      withConfigurationChange: (_ setup: () throws -> Void) throws -> Void = { try $0() }) async throws {
        let identity = WatchdogProbe.providerIdentity(daemonState: state, launchSnapshotProcess: LaunchAgent.launchSnapshot()?.process)
        try requireAccepted(identity, accepts)
        if let identity, identity.isCurrent(), !options.force {
            guard state?.processIdentity == identity, state?.lifecycle != nil else {
                throw ValidationError("This running provider does not expose graceful-drain control. Upgrade it, or explicitly use --force to interrupt it.")
            }
        }
        let hasControl = identity?.isCurrent() == true && state?.processIdentity == identity && state?.lifecycle != nil
        if !hasControl && !options.force && LaunchAgent.launchSnapshot()?.process != nil {
            throw ValidationError("Cannot confirm the running provider identity. No process or recovery setting was changed.")
        }
        let request = identity.flatMap { hasControl ? ProviderDrainRequest(target: $0, timeoutSeconds: options.timeout, force: options.force) : nil }
        let mailbox = identity.map { LifecycleMailbox(identity: $0) }
        let recovery = try ServiceRecoverySnapshot.capture()
        try withConfigurationChange {
            try publishWithRecoveryRollback(disable: {
                try WatchdogAgent.stop()
                try LaunchAgent.disableAutomaticStartup()
            }, publish: {
                if let request, let mailbox { try mailbox.writeRequest(request) }
            }, restore: { try recovery.restore() })
        }
        // Only a published request (or a confirmed stopped process) may
        // discard prior recovery history. Later drain timeouts stay fenced.
        try? FileManager.default.removeItem(at: WatchdogStateStore.path())

        if let request, let mailbox {
            sayLine("Draining accepted requests (deadline: \(options.timeout)s). New work is refused by the running provider.")
            do {
                let result = try await wait(request: request, mailbox: mailbox)
                let confirmation = result.coordinatorAcknowledged ? "received" : (result.outcome == .drained ? "not needed (no coordinator connection)" : "unconfirmed")
                sayLine("Drain \(result.outcome.rawValue): \(result.remaining) unfinished request(s); coordinator acknowledgement: \(confirmation).")
            } catch {
                guard options.force else { throw error }
                sayLine("Forced stop: drain acknowledgement unavailable; unfinished work will be interrupted.")
            }
        } else if options.force {
            sayLine("Forced lifecycle requested: unfinished work may be interrupted; completion is unconfirmed.")

        }
        if options.force, let identity, identity.isCurrent() {
            guard ProcessLifecycle.terminate(identity, gracePeriod: 1) else {
                throw ValidationError("Forced termination did not finish; the service remains disabled.")
            }
        }
    }

    /// Stop only a confirmed drained owner. A PID file alone never authorizes
    /// signalling a process, and ordinary replacement never escalates to SIGKILL.
    /// `accepts`: as for `drain`; any other running provider is refused before it is signalled.
    static func stopDrainedProvider(unloadService: Bool = true, daemonState: DaemonState? = DaemonStateFile.read(),
                                    accepts: (ProcessIdentity) -> Bool = { _ in true }) async throws {
        let launchIdentity = LaunchAgent.launchSnapshot()?.process
        let identity = WatchdogProbe.providerIdentity(daemonState: daemonState,
                                                      launchSnapshotProcess: LaunchAgent.launchSnapshot()?.process)
        try requireAccepted(identity, accepts)
        // Restart must keep the service loaded until restartAfterDrain reloads
        // its plist.
        if !unloadService && identity == launchIdentity { return }
        if unloadService && launchIdentity?.pid != ProcessInfo.processInfo.processIdentifier {
            try LaunchAgent.stop()
        }
        guard let identity, identity.pid != ProcessInfo.processInfo.processIdentifier, identity.isCurrent() else { return }
        try ProcessLifecycle.requestTermination(identity)
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while identity.isCurrent(), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard !identity.isCurrent() else {
            throw ValidationError("The drained provider is still shutting down. No replacement was started. Retry or explicitly use --force.")
        }
    }

    /// A running provider the caller did not mean is refused: it is neither drained nor signalled.
    static func requireAccepted(_ identity: ProcessIdentity?, _ accepts: (ProcessIdentity) -> Bool,
                                isCurrent: (ProcessIdentity) -> Bool = { $0.isCurrent() }) throws {
        guard let identity, isCurrent(identity), !accepts(identity) else { return }
        throw ValidationError("Provider process \(identity.pid) is not the provider service's process; it was not drained or signalled.")
    }

    enum ForegroundOwner: Equatable {
        case none
        case deferToInstanceLock
        case drain(ProcessIdentity)
        case unconfirmed
    }

    /// Compare kernel birth timestamps exactly, never against the wall clock.
    /// A mismatch can also be old daemon state during a new provider's startup.
    /// Never signal it or assume the instance is free: the caller must still take
    /// the kernel lock before publishing its PID or doing any housekeeping.
    static func foregroundOwner(pidFilePID: Int32?, liveIdentity: ProcessIdentity?,
                                recordedIdentity: ProcessIdentity?, currentPID: Int32,
                                isGone: (Int32) -> Bool = { kill($0, 0) == -1 && errno == ESRCH }) -> ForegroundOwner {
        guard let pid = pidFilePID, pid > 0, pid != currentPID else { return .none }
        guard let liveIdentity else { return isGone(pid) ? .none : .unconfirmed }
        guard liveIdentity.pid == pid, liveIdentity.startTimeMicros > 0,
              let recordedIdentity, recordedIdentity.pid == pid, recordedIdentity.startTimeMicros > 0
        else { return .unconfirmed }
        return recordedIdentity == liveIdentity ? .drain(liveIdentity) : .deferToInstanceLock
    }

    static func prepareForegroundReplacement(options: DrainOptions) async throws {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let pid = ProcessLifecycle.existingPID()
        let owner = foregroundOwner(pidFilePID: pid, liveIdentity: pid.flatMap { ProcessIdentity.read(pid: $0) },
                                    recordedIdentity: DaemonStateFile.read()?.processIdentity, currentPID: currentPID)
        switch owner {
        case .none, .deferToInstanceLock:
            return
        case .unconfirmed:
            throw ValidationError("A live process owns the provider PID file, but its identity cannot be confirmed. No process was stopped.")
        case .drain(let confirmed):
            guard LaunchAgent.launchSnapshot()?.process?.pid != currentPID else {
                throw ValidationError("The previous provider is still exiting. This launch did not replace or signal it; retry after it finishes.")
            }
            let session = try await prepare(options: options, accepts: { $0 == confirmed })
            defer { session.release() }
            try await stopDrainedProvider(accepts: { $0 == confirmed })
        }
    }

    static func wait(request: ProviderDrainRequest, mailbox: LifecycleMailbox) async throws -> ProviderDrainStatus {
        let allowance = request.force ? 15 : request.timeoutSeconds + 10
        let deadline = ContinuousClock.now.advanced(by: .seconds(allowance))
        var lastRemaining: Int?
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let status = mailbox.readStatus(), status.requestID == request.id {
                if lastRemaining != status.remaining {
                    if status.outcome == .draining && status.remaining == 0 && !status.coordinatorAcknowledged {
                        sayLine("  Requests finished; waiting for coordinator usage acknowledgement")
                    } else {
                        sayLine("  \(status.remaining) accepted request(s) remaining")
                    }
                    lastRemaining = status.remaining
                }
                switch status.outcome {
                case .drained, .forced: return status
                case .timedOut, .busy:
                    throw ValidationError(drainFailureMessage(status))
                case .serving, .draining: break
                }
            }
            guard request.target.isCurrent() else {
                throw ValidationError("Provider exited before confirming its drain. Completion is unconfirmed; no restart was issued.")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw ValidationError("No completed drain acknowledgement before the deadline. Service remains disabled and may still be draining. Repeat stop/restart, or explicitly use --force.")
    }

    static func drainFailureMessage(_ status: ProviderDrainStatus) -> String {
        if status.remaining == 0 {
            return "Drain did not complete: no unfinished requests remain; still waiting for shutdown "
                + "(check coordinator acknowledgement, App Attest and a sealed or still-retiring native model); coordinator acknowledgement \(status.coordinatorAcknowledged). "
                + "The service remains draining with automatic restart disabled. Repeat stop/restart to wait again, or explicitly pass --force."
        }
        return "Drain did not complete: \(status.remaining) unfinished request(s), coordinator acknowledgement \(status.coordinatorAcknowledged). "
            + "The service remains draining with automatic restart disabled. Repeat stop/restart to wait again, or explicitly pass --force."
    }

    static func waitForRestart(previous: ProcessIdentity?, timeout: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let state = DaemonStateFile.read(),
               restartReady(state: state, previous: previous, now: Date().timeIntervalSince1970) {
                sayLine("Provider restarted and freshly authorized (\(state.trust?.authorization?.path ?? "unknown")).")
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw ValidationError("Restart launched, but fresh authorization was not confirmed within \(timeout)s. The new service is still starting; inspect \(BuildEnvironment.current.cliName) status. No second restart was issued.")
    }

    /// Waits for the service `restart` or `update` relaunched, as it serves (`SavedChoiceService.Alignment.mode`): Only
    /// me until its local API answers (`waitForLocalRestart`), any other until it is freshly authorized
    /// (`waitForRestart`).
    static func waitForRestartedService(serving mode: LocalSettings.Mode?, previous: ProcessIdentity?, timeout: Int,
                                        look: DarkbloomCommandLook) async throws {
        if mode == .local {
            try await look.working("Waiting for Only me's local API") {
                try await waitForLocalRestart(previous: previous, timeout: timeout)
            }
        } else {
            try await look.working("Waiting for the restarted provider's fresh authorization") {
                try await waitForRestart(previous: previous, timeout: timeout)
            }
        }
    }

    /// Only me's service after a restart: ready once a new process serves its local API (`local.json`, written once
    /// it listens). Only me never contacts Darkbloom, so there is no authorization to wait for.
    static func waitForLocalRestart(previous: ProcessIdentity?, timeout: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let state = DaemonStateFile.read(), let info = LocalEndpoint.readLiveInfo(),
               localRestartReady(state: state, info: info, previous: previous, now: Date().timeIntervalSince1970) {
                sayLine("Only me restarted: \(info.baseURL)")
                return
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw ValidationError("Restart launched, but this Mac's local API didn't answer within \(timeout)s. The service is "
            + "still starting; `\(BuildEnvironment.current.cliName) status` shows it. No second restart was issued.")
    }

    static func localRestartReady(state: DaemonState, info: LocalEndpoint.Info, previous: ProcessIdentity?, now: Double,
                                  isCurrent: (ProcessIdentity) -> Bool = { $0.isCurrent() }) -> Bool {
        guard !state.isStale(now: now), state.servesOnlyItsOwner, let identity = state.processIdentity,
              identity != previous, isCurrent(identity) else { return false }
        return info.pid == identity.pid
    }

    static func restartReady(state: DaemonState, previous: ProcessIdentity?, now: Double,
                             isCurrent: (ProcessIdentity) -> Bool = { $0.isCurrent() }) -> Bool {
        guard !state.isStale(now: now), let identity = state.processIdentity,
              identity != previous, isCurrent(identity), let trust = state.trust,
              trust.receivedAt >= state.startedAt, trust.receivedAt <= now, now - trust.receivedAt <= 90,
              trust.status == "online" || trust.status == "serving", let auth = trust.authorization else { return false }
        return auth.hasCurrentAppAttestAuthorization(now: now) || ((auth.path == "legacy" || auth.path == "self_route") && !auth.sessionID.isEmpty)
    }

}
