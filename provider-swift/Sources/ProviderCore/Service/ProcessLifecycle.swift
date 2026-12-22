/// ProcessLifecycle -- single-instance enforcement and OS-level helpers
/// that every long-running provider process needs (PID file, caffeinate
/// sleep prevention).
///
/// CLI lifecycle commands drain and stop the old owner before these helpers
/// acquire a kernel-owned instance lock, publish the new PID, and spawn `caffeinate -s -i -w <pid>` so the
/// system doesn't sleep mid-inference.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum ProcessLifecycle {

    /// Default PID file location: `~/.darkbloom/provider.pid`
    /// (`LocationOverride.pidFile` moves it, e.g. for multi-instance testing).
    public static func defaultPIDFile() -> URL {
        if let override = LocationOverride.pidFile.value() {
            return URL(fileURLWithPath: override)
        }
        return BuildEnvironment.current.installDirectory()
            .appendingPathComponent("provider.pid")
    }

    private static let instanceLocks = InstanceLocks()

    private final class InstanceLocks: @unchecked Sendable {
        let mutex = NSLock()
        var held: [URL: UpdateProcessLock] = [:]
    }

    public enum InstanceError: Error, CustomStringConvertible {
        case alreadyRunning(Int32)
        public var description: String {
            switch self {
            case .alreadyRunning(let pid): return "Provider process \(pid) is still running. Drain it with \(BuildEnvironment.current.cliName) stop/restart before replacing it."
            }
        }
    }

    /// The kernel lock is held for the process lifetime. This low-level handoff
    /// never signals an existing owner: CLI lifecycle commands own draining.
    @discardableResult
    public static func acquireSingleInstanceLock(
        at pidFile: URL = ProcessLifecycle.defaultPIDFile(),
        stateFile: URL = DaemonStateFile.path()
    ) throws -> URL {
        try instanceLocks.mutex.withLock {
            if instanceLocks.held[pidFile] != nil { return pidFile }
            let lock = try UpdateProcessLock.acquire(at: pidFile.appendingPathExtension("lock"), operation: "provider-instance")
            // A live PID alone is not ownership: after a crash the kernel can
            // reuse that number while the instance lock is free. Preserve the
            // legacy unlocked provider only when its state proves the exact
            // process identity still owns this PID file.
            if let existing = readPID(at: pidFile), existing != getpid(),
               let identity = DaemonStateFile.read(from: stateFile)?.processIdentity,
               identity.pid == existing, identity.isCurrent() {
                lock.release()
                throw InstanceError.alreadyRunning(existing)
            }
            try "\(getpid())\n".write(to: pidFile, atomically: true, encoding: .utf8)
            instanceLocks.held[pidFile] = lock
            return pidFile
        }
    }

    /// Holds the provider instance lock without becoming the provider, so no provider (launchd or foreground) starts
    /// until the hold is released: its `acquireSingleInstanceLock` fails as busy. Busy, with the provider that holds
    /// it, while one runs; throws when the lock cannot be opened.
    public static func holdStartsOut(operation: String,
                                     at pidFile: URL = ProcessLifecycle.defaultPIDFile()) throws -> UpdateProcessLock.Attempt {
        try UpdateProcessLock.attempt(at: pidFile.appendingPathExtension("lock"), operation: operation)
    }

    public static func existingPID(at pidFile: URL = ProcessLifecycle.defaultPIDFile()) -> Int32? {
        readPID(at: pidFile)
    }

    public static func requestTermination(_ identity: ProcessIdentity) throws {
        guard identity.isCurrent() else { return }
        guard var token = terminationToken(for: identity) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        }
        guard proc_signal_with_audittoken(&token, SIGTERM) == 0 || errno == ESRCH else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    /// Read the kernel token between two identity checks. Even if the owner
    /// exits after the second check, the kernel checks the token's PID version
    /// at signal delivery. Never fall back to signalling the numeric PID.
    static func terminationToken(for identity: ProcessIdentity,
                                 read: (Int32) -> ProcessIdentity? = { ProcessIdentity.read(pid: $0) },
                                 tokenForPID: (Int32) -> audit_token_t? = kernelAuditToken) -> audit_token_t? {
        guard identity.pid > 0, identity.startTimeMicros > 0, read(identity.pid) == identity,
              let token = tokenForPID(identity.pid), token.val.5 == UInt32(identity.pid), token.val.7 != 0,
              read(identity.pid) == identity else { return nil }
        return token
    }

    private static func kernelAuditToken(_ pid: Int32) -> audit_token_t? {
        var task: mach_port_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var token = audit_token_t()
        let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, Int(count) == words else { return nil }
        return token
    }

    /// Acquire the production media-serving lock, then perform the one launch
    /// housekeeping pass shared by standalone and coordinator-connected modes.
    /// Keeping the operations in one seam makes their ordering non-optional:
    /// cleanup never races an older provider instance that still owns a legacy
    /// artifact, and connected startup cannot repeat telemetry cleanup during
    /// later client configuration.
    @discardableResult
    public static func acquireMediaServingLock(
        at pidFile: URL = ProcessLifecycle.defaultPIDFile()
    ) throws -> URL {
        try acquireMediaServingLock(
            acquireLock: {
                try acquireSingleInstanceLock(at: pidFile)
            },
            purgeLegacyTelemetryQueue: {
                TelemetryOverflowQueue.shared.purge()
            },
            purgeLegacyVideoFiles: {
                MediaIngest.purgeLegacyVideoTempFiles()
            })
    }

    /// Dependency seam for the ordering and exactly-once contract above.
    @discardableResult
    static func acquireMediaServingLock(
        acquireLock: () throws -> URL,
        purgeLegacyTelemetryQueue: () -> Void,
        purgeLegacyVideoFiles: () -> Void
    ) rethrows -> URL {
        let pidFile = try acquireLock()
        purgeLegacyTelemetryQueue()
        purgeLegacyVideoFiles()
        return pidFile
    }

    /// A sealed connected provider can finish its run loop with native memory
    /// still charged. Keep the kernel lock until process exit in that case,
    /// including while the CLI unwinds after an error. A later start handles
    /// the stale PID file using the ordinary identity and lock checks.
    public static func finishConnectedServing() {
        finishConnectedServing(at: defaultPIDFile(), registry: .shared)
    }

    static func finishConnectedServing(at pidFile: URL, registry: MiMoV26NativeLoadRegistry) {
        guard !registry.hasRetainedFault else { return }
        releaseSingleInstanceLock(at: pidFile)
    }

    /// Remove the PID file. Best-effort -- it's never an error if the file
    /// is gone.
    public static func releaseSingleInstanceLock(
        at pidFile: URL = ProcessLifecycle.defaultPIDFile()
    ) {
        instanceLocks.mutex.withLock {
            if readPID(at: pidFile) == getpid() { try? FileManager.default.removeItem(at: pidFile) }
            instanceLocks.held.removeValue(forKey: pidFile)?.release()
        }
    }

    /// Spawn `/usr/bin/caffeinate -s -i -w <pid>` in the background so the
    /// system doesn't sleep while we're serving. Caffeinate exits on its
    /// own when our PID dies, so we don't need to track its handle.
    ///
    /// Returns true if the helper was spawned, false otherwise.
    @discardableResult
    public static func preventSystemSleep() -> Bool {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        process.arguments = ["-s", "-i", "-w", "\(myPID)"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }

    /// Replace this process image with the current executable and argv.
    /// Only for a provider that launchd does not run (`RelaunchRoute.exec`).
    public static func execCurrentProcess() throws -> Never {
        #if canImport(Darwin)
        guard let executablePath = Bundle.main.executablePath else {
            throw NSError(
                domain: "ProcessLifecycle",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "could not determine current executable path"]
            )
        }

        let argvStrings = [executablePath] + Array(CommandLine.arguments.dropFirst())
        let cStrings = argvStrings.compactMap { strdup($0) }
        defer {
            for ptr in cStrings {
                free(ptr)
            }
        }

        var argv: [UnsafeMutablePointer<CChar>?] = cStrings.map { $0 }
        argv.append(nil)
        var execError: Int32 = 0
        ProviderStopSignals.withHangupAsAtStart {
            execv(executablePath, &argv)
            execError = errno
        }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(execError),
            userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(execError))]
        )
        #else
        throw NSError(
            domain: "ProcessLifecycle",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "exec is only supported on Darwin"]
        )
        #endif
    }

    // MARK: - Launchd-Aware Restart

    /// How a provider relaunch reaches its new process.
    public enum RelaunchRoute: Sendable, Equatable {
        /// `launchctl kickstart -k`: launchd stops this process and starts a
        /// new one from the plist.
        case launchd
        /// `execv` in place: the same kernel process runs the new image.
        case exec

        /// launchd only when this process is the provider agent's job. A
        /// foreground `start` beside a loaded agent, or a cluster member, keeps
        /// exec, so it never hands its work to a different process.
        public static func current() -> RelaunchRoute {
            LaunchAgent.isCurrentProcessJob() ? .launchd : .exec
        }
    }

    /// Restart the provider process after a self-update (startup or
    /// background) or for App Attest recovery.
    ///
    /// On `RelaunchRoute.launchd`, delegates to `LaunchAgent.restart()`
    /// (`launchctl kickstart -k`), which is a single atomic launchd operation:
    /// it kills this instance and relaunches the service from the same plist
    /// (picking up the freshly-installed binary). launchd — not this process —
    /// performs the kill+relaunch, so it completes even after we exit. On
    /// `RelaunchRoute.exec`, `execCurrentProcess()` (execv) replaces the
    /// process image in place.
    /// `cause` is recorded in the run marker so the next process reports
    /// `start_reason` (update vs App Attest stall restart).
    public static func restartAfterUpdate(cause: ProviderRunMarker.ExitCause = .update,
                                          route: RelaunchRoute = .current()) throws -> Never {
        ProviderProcessRun.finish(cause: cause)
        do {
            switch route {
            case .launchd:
                // kickstart -k kills us and relaunches the service in place.
                // Issue it, then exit so launchd is free to bring the new
                // binary up cleanly (it may already have signalled us; the
                // exit is the belt-and-suspenders path).
                try LaunchAgent.restart()
                Thread.sleep(forTimeInterval: 2.0)
                exit(0)
            case .exec:
                try execCurrentProcess()
            }
        } catch {
            // Still serving: a later crash must read as unclean again.
            ProviderProcessRun.resume()
            throw error
        }
    }

    /// Terminate only the exact kernel process identity supplied by the caller.
    /// PID reuse can never redirect the signal to an unrelated process.
    public static func terminate(
        _ identity: ProcessIdentity,
        gracePeriod: TimeInterval = 2
    ) -> Bool {
        guard var token = terminationToken(for: identity) else { return false }
        guard proc_signal_with_audittoken(&token, SIGTERM) == 0 || errno == ESRCH else { return false }
        let deadline = Date().addingTimeInterval(gracePeriod)
        while Date() < deadline, identity.isCurrent() {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if identity.isCurrent() {
            guard proc_signal_with_audittoken(&token, SIGKILL) == 0 || errno == ESRCH else { return false }
        }
        let killDeadline = Date().addingTimeInterval(1)
        while Date() < killDeadline, identity.isCurrent() {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return !identity.isCurrent()
    }

    // MARK: - Internals

    private static func readPID(at url: URL) -> Int32? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int32(trimmed)
    }

    private static func sendSignal(_ signo: Int32, to pid: Int32) {
        _ = kill(pid, signo)
    }
}
