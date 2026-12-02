import Foundation

/// The first statement of every Darkbloom executable's `main`: removes the
/// exception handlers the process was started with, before any key, prompt or
/// model exists, and records whether any was left. Code that is about to hold
/// keys, prompts or answers calls `requireClean()` (or `exitUnlessClean(as:)`):
/// `darkbloom` (serving and every other non-diagnostic command), the enclave
/// helper and the cluster worker refuse; the planner and the root fan helper,
/// which hold neither, only record.
public enum ProcessStartupHardening {
    public struct Outcome: Equatable, Sendable {
        /// The handlers present at launch; nil when they could not be read.
        public let inherited: InheritedExceptionPorts.Handlers?
        /// The handlers present after the removal; nil when they could not be read.
        public let remaining: InheritedExceptionPorts.Handlers?
        public let removalAccepted: Bool
        /// True when pre-Metal dangerous environment variables were scrubbed via `unsetenv()`.
        public let environmentScrubbed: Bool
        /// Sorted names (never values) of environment variables scrubbed at launch.
        public let scrubbedEnvironmentKeys: [String]
        /// True when `PT_DENY_ATTACH` succeeded (or is active with no debugger attached).
        public let antiDebugEnabled: Bool
        /// True when `setrlimit(RLIMIT_CORE, 0)` succeeded.
        public let coreDumpsDisabled: Bool
        /// True when async-signal-safe crash-signal `_exit(128 + sig)` handlers are installed.
        public let crashSignalsSuppressed: Bool

        public init(
            inherited: InheritedExceptionPorts.Handlers?,
            remaining: InheritedExceptionPorts.Handlers?,
            removalAccepted: Bool,
            environmentScrubbed: Bool = true,
            scrubbedEnvironmentKeys: [String] = [],
            antiDebugEnabled: Bool = true,
            coreDumpsDisabled: Bool = true,
            crashSignalsSuppressed: Bool = false
        ) {
            self.inherited = inherited
            self.remaining = remaining
            self.removalAccepted = removalAccepted
            self.environmentScrubbed = environmentScrubbed
            self.scrubbedEnvironmentKeys = scrubbedEnvironmentKeys
            self.antiDebugEnabled = antiDebugEnabled
            self.coreDumpsDisabled = coreDumpsDisabled
            self.crashSignalsSuppressed = crashSignalsSuppressed
        }

        /// Removed and confirmed: no handler this process did not choose is left.
        public var isClean: Bool { removalAccepted && remaining?.isEmpty == true }

        /// Strict ZTEP v0 Sovereign Serving Mode startup posture: inherited
        /// exception ports cleared, pre-Metal env scrubbed, `PT_DENY_ATTACH`
        /// active, `RLIMIT_CORE=0`, and `.ips`-suppressing crash handlers armed.
        public var isSovereignClean: Bool {
            isClean && environmentScrubbed && antiDebugEnabled && coreDumpsDisabled && crashSignalsSuppressed
        }
    }

    public enum Refusal: Error, Equatable, CustomStringConvertible {
        /// `applyAtLaunch()` never ran in this process.
        case notApplied
        /// The removal was refused or a handler is still present.
        case handlersRemain
        /// One or more Sovereign Serving Mode native hardening requirements failed.
        case sovereignHardeningIncomplete(missing: [String])

        public var description: String {
            switch self {
            case .notApplied:
                "process startup hardening did not run; this process will not serve"
            case .handlersRemain:
                "process startup hardening could not be applied; this process will not serve"
            case .sovereignHardeningIncomplete(let missing):
                "sovereign process startup hardening incomplete (\(missing.joined(separator: ", "))); this process will not serve sovereign tier"
            }
        }
    }

    /// Removes dangerous pre-Metal environment variables, clears inherited Mach
    /// exception handlers, disables core dumps (`RLIMIT_CORE=0`), and applies
    /// `PT_DENY_ATTACH` once at launch; later calls return the recorded outcome.
    @discardableResult
    public static func applyAtLaunch() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        if let recorded { return recorded }
        let scrubbedKeys = StartupEnvironmentScrubber.scrubAll()
        let inherited = InheritedExceptionPorts.current()
        let accepted = InheritedExceptionPorts.removeAll()
        let remaining = InheritedExceptionPorts.current()
        let coreDumpsDisabled = ProcessNativeHardening.disableCoreDumps()
        let antiDebugEnabled = ProcessNativeHardening.applyDenyDebuggerAttachment()
        let outcome = Outcome(
            inherited: inherited,
            remaining: remaining,
            removalAccepted: accepted,
            environmentScrubbed: true,
            scrubbedEnvironmentKeys: scrubbedKeys,
            antiDebugEnabled: antiDebugEnabled,
            coreDumpsDisabled: coreDumpsDisabled,
            crashSignalsSuppressed: false
        )
        recorded = outcome
        return outcome
    }

    /// Installs async-signal-safe `sigaction` handlers (`_exit(128 + sig)`) for
    /// `SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`, and `SIGFPE` so
    /// forced crash signals write zero `.ips` register crash reports.
    ///
    /// Called immediately after `reportIfRequested()` in `darkbloom` and
    /// `darkbloom-cluster-worker` (keeping `DARKBLOOM_STARTUP_HARDENING_HOLD=1`
    /// signal-delivery verification intact while arming every real run prior to
    /// Metal, key, or model initialization).
    @discardableResult
    public static func installCrashSignalSuppression() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let installed = ProcessNativeHardening.installCrashSignalSuppression()
        if let current = recorded {
            recorded = Outcome(
                inherited: current.inherited,
                remaining: current.remaining,
                removalAccepted: current.removalAccepted,
                environmentScrubbed: current.environmentScrubbed,
                scrubbedEnvironmentKeys: current.scrubbedEnvironmentKeys,
                antiDebugEnabled: current.antiDebugEnabled,
                coreDumpsDisabled: current.coreDumpsDisabled,
                crashSignalsSuppressed: installed
            )
        }
        return installed
    }

    /// The recorded outcome; nil when `applyAtLaunch()` has not run.
    public static var outcome: Outcome? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Throws unless `applyAtLaunch()` ran and left no handler.
    public static func requireClean() throws {
        guard let outcome else { throw Refusal.notApplied }
        guard outcome.isClean else { throw Refusal.handlersRemain }
    }

    /// Throws fail-closed unless every ZTEP v0 Sovereign Serving Mode startup
    /// hardening invariant holds (inherited exception ports cleared, pre-Metal
    /// env scrubbed, `PT_DENY_ATTACH`, `RLIMIT_CORE=0`, crash signal suppression).
    public static func requireSovereignClean() throws {
        guard let outcome else { throw Refusal.notApplied }
        try requireSovereignClean(outcome)
    }

    /// Pure testable evaluator for `requireSovereignClean()`.
    public static func requireSovereignClean(_ outcome: Outcome) throws {
        var missing: [String] = []
        if !outcome.isClean { missing.append("inherited_exception_ports") }
        if !outcome.environmentScrubbed { missing.append("environment_scrub") }
        if !outcome.antiDebugEnabled { missing.append("pt_deny_attach") }
        if !outcome.coreDumpsDisabled { missing.append("rlimit_core_zero") }
        if !outcome.crashSignalsSuppressed { missing.append("crash_signal_suppression") }
        if !missing.isEmpty {
            throw Refusal.sovereignHardeningIncomplete(missing: missing)
        }
    }

    /// `requireClean()` for an executable that has no diagnostics to offer:
    /// prints `<executable>: <refusal>` to standard error and exits 1.
    public static func exitUnlessClean(as executable: String) {
        do {
            try requireClean()
        } catch {
            FileHandle.standardError.write(Data("\(executable): \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    /// The only argument that makes an executable print its startup record
    /// (`report`) and exit, before it does anything else.
    public static let reportArgument = "--report-startup-hardening"

    /// Tests: `1` makes an executable print its startup record and then wait
    /// for a signal, before it does anything else, whatever its arguments, so
    /// a test can end it right after startup and see whether any exception
    /// handler is still told about it.
    public static let holdEnvironmentKey = "DARKBLOOM_STARTUP_HARDENING_HOLD"

    /// Prints the startup record and exits 0 when `arguments` (without the
    /// executable path) is exactly `reportArgument`; prints it and waits for a
    /// signal when `holdEnvironmentKey` is `1`; otherwise returns.
    public static func reportIfRequested(_ arguments: [String] = Array(CommandLine.arguments.dropFirst()),
                                         environment: [String: String] = ProcessInfo.processInfo.environment) {
        if arguments == [reportArgument] {
            FileHandle.standardOutput.write(Data((report() + "\n").utf8))
            exit(0)
        }
        guard environment[holdEnvironmentKey] == "1" else { return }
        FileHandle.standardError.write(Data(
            "\(ProcessInfo.processInfo.processName): \(holdEnvironmentKey)=1 (a test setting): holding after startup\n".utf8))
        FileHandle.standardOutput.write(Data((report() + "\n").utf8))
        while true { pause() }
    }

    /// One JSON line: whether the removal ran, whether it left the process
    /// clean, and the masks found at launch and now. Keys are sorted;
    /// `abort-after-startup.c` and the worker's `run.sh` match on that order.
    public static func report() -> String {
        let recorded = outcome
        let now = recorded?.remaining ?? InheritedExceptionPorts.current()
        var fields: [String: Any] = [
            "applied": recorded != nil,
            "clean": recorded?.isClean ?? false,
        ]
        if let inherited = recorded?.inherited {
            fields["inherited_task"] = Int(inherited.task)
            fields["inherited_thread"] = Int(inherited.thread)
        }
        if let now {
            fields["remaining_task"] = Int(now.task)
            fields["remaining_thread"] = Int(now.thread)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: Outcome?
}
