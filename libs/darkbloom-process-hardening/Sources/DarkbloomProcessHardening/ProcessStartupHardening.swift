import Foundation

/// The first statement of every Darkbloom executable's `main`: removes the
/// exception handlers the process was started with, before any key, prompt,
/// Foundation allocation, or model exists, then performs a pure-POSIX pre-Metal
/// environment scrub (`StartupEnvironmentScrubber.scrubAllPOSIX()`).
///
/// Sovereign-specific invasive hardening (`PT_DENY_ATTACH`, `RLIMIT_CORE=0`,
/// `sigaltstack` + `SA_ONSTACK` `_exit(128 + sig)` `.ips` suppression) lives in
/// `applySovereign()` and is invoked ONLY once Sovereign Serving Mode activates
/// — preserving `FatalCrashReport`, `darkbloom report`, lldb/Instruments, and
/// cluster supervisor `.uncaughtSignal` behavior for all non-sovereign runs.
public enum ProcessStartupHardening {
    public struct Outcome: Equatable, Sendable {
        /// The handlers present at launch; nil when they could not be read.
        public let inherited: InheritedExceptionPorts.Handlers?
        /// The handlers present after the removal; nil when they could not be read.
        public let remaining: InheritedExceptionPorts.Handlers?
        public let removalAccepted: Bool
        /// True when pure-POSIX pre-Metal env scrub ran at launch.
        public let environmentScrubbed: Bool
        /// Sorted names (never values) of dangerous variables scrubbed at launch.
        public let scrubbedEnvironmentKeys: [String]
        /// True iff `ptrace(PT_DENY_ATTACH)` actually succeeded (errno == 0).
        public let antiDebugEnabled: Bool
        /// Raw `errno` from `PT_DENY_ATTACH` (0 on success or when not yet applied).
        public let antiDebugErrno: Int32
        /// True iff `setrlimit(RLIMIT_CORE, 0)` succeeded.
        public let coreDumpsDisabled: Bool
        /// True iff `SA_ONSTACK` async-signal-safe `_exit(128 + sig)` handlers are active.
        public let crashSignalsSuppressed: Bool
        /// True iff `sigaltstack` succeeded for stack-overflow crash handling.
        public let altStackInstalled: Bool

        /// Fail-closed defaults (`false`) for sovereign-only fields so a caller
        /// constructing a base launch `Outcome` can never accidentally claim
        /// sovereign hardening without running `applySovereign()`.
        public init(
            inherited: InheritedExceptionPorts.Handlers?,
            remaining: InheritedExceptionPorts.Handlers?,
            removalAccepted: Bool,
            environmentScrubbed: Bool = false,
            scrubbedEnvironmentKeys: [String] = [],
            antiDebugEnabled: Bool = false,
            antiDebugErrno: Int32 = 0,
            coreDumpsDisabled: Bool = false,
            crashSignalsSuppressed: Bool = false,
            altStackInstalled: Bool = false
        ) {
            self.inherited = inherited
            self.remaining = remaining
            self.removalAccepted = removalAccepted
            self.environmentScrubbed = environmentScrubbed
            self.scrubbedEnvironmentKeys = scrubbedEnvironmentKeys
            self.antiDebugEnabled = antiDebugEnabled
            self.antiDebugErrno = antiDebugErrno
            self.coreDumpsDisabled = coreDumpsDisabled
            self.crashSignalsSuppressed = crashSignalsSuppressed
            self.altStackInstalled = altStackInstalled
        }

        /// Removed and confirmed: no handler this process did not choose is left.
        public var isClean: Bool { removalAccepted && remaining?.isEmpty == true }

        /// Strict ZTEP v0 Sovereign Serving Mode startup posture: inherited
        /// exception ports cleared, pre-Metal POSIX env scrubbed, `PT_DENY_ATTACH`
        /// succeeded, `RLIMIT_CORE=0`, and `.ips`-suppressing crash handlers armed.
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

    /// Removes inherited Mach exception handlers FIRST (before any Foundation
    /// allocation), then runs the pure-POSIX pre-Metal environment scrub.
    /// Does NOT install `PT_DENY_ATTACH`, `RLIMIT_CORE=0`, or `_exit` crash
    /// handlers so non-sovereign runs remain 100% unchanged.
    @discardableResult
    public static func applyAtLaunch() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        if let recorded { return recorded }
        // 1. Remove inherited Mach exception ports FIRST (before any Foundation work).
        let inherited = InheritedExceptionPorts.current()
        let accepted = InheritedExceptionPorts.removeAll()
        let remaining = InheritedExceptionPorts.current()
        // 2. Pure-POSIX `environ` + `unsetenv` scrub (no ProcessInfo allocation).
        // When a developer explicitly sets `DARKBLOOM_DISABLE_SOVEREIGN=1`,
        // skip unsetting so non-sovereign Metal/Malloc debugging stays intact.
        let sovereignDisabled: Bool = {
            guard let raw = getenv("DARKBLOOM_DISABLE_SOVEREIGN") else { return false }
            let value = String(cString: raw)
            return value == "1" || value == "true" || value == "yes" || value == "on"
        }()
        let scrubbedKeys = sovereignDisabled ? [] : StartupEnvironmentScrubber.scrubAllPOSIX()
        let outcome = Outcome(
            inherited: inherited,
            remaining: remaining,
            removalAccepted: accepted,
            environmentScrubbed: !sovereignDisabled,
            scrubbedEnvironmentKeys: scrubbedKeys,
            antiDebugEnabled: false,
            antiDebugErrno: 0,
            coreDumpsDisabled: false,
            crashSignalsSuppressed: false,
            altStackInstalled: false
        )
        recorded = outcome
        return outcome
    }

    /// Applies sovereign-only process hardening (`RLIMIT_CORE=0`,
    /// `PT_DENY_ATTACH`, `sigaltstack`, and `SA_ONSTACK` `_exit(128 + sig)`
    /// crash-signal suppression) once Sovereign Serving Mode preflight passes.
    ///
    /// Never called for non-sovereign serving, diagnostics, or `--hold` tests.
    @discardableResult
    public static func applySovereign() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        let base: Outcome
        if let existing = recorded {
            base = existing
        } else {
            let inherited = InheritedExceptionPorts.current()
            let accepted = InheritedExceptionPorts.removeAll()
            let remaining = InheritedExceptionPorts.current()
            let scrubbedKeys = StartupEnvironmentScrubber.scrubAllPOSIX()
            base = Outcome(
                inherited: inherited,
                remaining: remaining,
                removalAccepted: accepted,
                environmentScrubbed: true,
                scrubbedEnvironmentKeys: scrubbedKeys
            )
        }
        let coreDumpsDisabled = ProcessNativeHardening.disableCoreDumps()
        let denyResult = ProcessNativeHardening.applyDenyDebuggerAttachment()
        let crashResult = ProcessNativeHardening.installCrashSignalSuppression()
        let updated = Outcome(
            inherited: base.inherited,
            remaining: base.remaining,
            removalAccepted: base.removalAccepted,
            environmentScrubbed: base.environmentScrubbed,
            scrubbedEnvironmentKeys: base.scrubbedEnvironmentKeys,
            antiDebugEnabled: denyResult.succeeded,
            antiDebugErrno: denyResult.errnoValue,
            coreDumpsDisabled: coreDumpsDisabled,
            crashSignalsSuppressed: crashResult.signalsInstalled,
            altStackInstalled: crashResult.altStackInstalled
        )
        recorded = updated
        return updated
    }

    /// Re-asserts async-signal-safe `SA_ONSTACK` `_exit(128 + sig)` crash
    /// suppression in Sovereign Serving Mode after any third-party/runtime
    /// setup step so `.ips` register crash reports remain suppressed.
    @discardableResult
    public static func reassertCrashSignalSuppression() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let crashResult = ProcessNativeHardening.installCrashSignalSuppression()
        if let current = recorded {
            recorded = Outcome(
                inherited: current.inherited,
                remaining: current.remaining,
                removalAccepted: current.removalAccepted,
                environmentScrubbed: current.environmentScrubbed,
                scrubbedEnvironmentKeys: current.scrubbedEnvironmentKeys,
                antiDebugEnabled: current.antiDebugEnabled,
                antiDebugErrno: current.antiDebugErrno,
                coreDumpsDisabled: current.coreDumpsDisabled,
                crashSignalsSuppressed: crashResult.signalsInstalled,
                altStackInstalled: crashResult.altStackInstalled
            )
        }
        return crashResult.signalsInstalled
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
