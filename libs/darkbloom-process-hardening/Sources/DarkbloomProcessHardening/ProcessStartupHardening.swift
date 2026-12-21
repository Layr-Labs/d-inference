import Foundation

/// The first statement of every Darkbloom executable's `main`: removes the
/// exception handlers the process was started with, before any key, prompt or
/// model exists, and records whether any was left. Code that is about to hold
/// keys, prompts or answers calls `requireClean()` (or `exitUnlessClean(as:)`):
/// `darkbloom` (serving and every other non-diagnostic command), the enclave
/// helper and the cluster worker refuse; the planner and the root fan helper,
/// which hold neither, only record. A release build's serving CLI and cluster
/// worker also require `ProcessServingGate` before they hold prompts.
public enum ProcessStartupHardening {
    public struct Outcome: Equatable, Sendable {
        /// The handlers present at launch; nil when they could not be read.
        public let inherited: InheritedExceptionPorts.Handlers?
        /// The handlers present after the removal; nil when they could not be read.
        public let remaining: InheritedExceptionPorts.Handlers?
        public let removalAccepted: Bool
        /// The Mach IPC policy the kernel started this process under
        /// (`MachIPCPolicy`); nil when the kernel does not report it.
        public let ipcPolicy: UInt32?

        public init(inherited: InheritedExceptionPorts.Handlers?, remaining: InheritedExceptionPorts.Handlers?,
                    removalAccepted: Bool, ipcPolicy: UInt32? = nil) {
            self.inherited = inherited
            self.remaining = remaining
            self.removalAccepted = removalAccepted
            self.ipcPolicy = ipcPolicy
        }

        /// Removed and confirmed: no handler this process did not choose is left.
        public var isClean: Bool { removalAccepted && remaining?.isEmpty == true }
    }

    public enum Refusal: Error, Equatable, CustomStringConvertible {
        /// `applyAtLaunch()` never ran in this process.
        case notApplied
        /// The removal was refused or a handler is still present.
        case handlersRemain

        public var description: String {
            switch self {
            case .notApplied:
                "process startup hardening did not run; this process will not serve"
            case .handlersRemain:
                "process startup hardening could not be applied; this process will not serve"
            }
        }
    }

    /// Removes the inherited handlers once and records the outcome; later
    /// calls return the first outcome.
    @discardableResult
    public static func applyAtLaunch() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        if let recorded { return recorded }
        let exposingHandlerKey = PreDyldTrampoline.exposingHandlerKey
        let tainted = getenv(exposingHandlerKey) != nil
        if tainted { unsetenv(exposingHandlerKey) }
        var inherited = InheritedExceptionPorts.current()
        if tainted, inherited?.exposesProcess != true {
            inherited = .init(task: inherited?.task ?? 0, thread: inherited?.thread ?? 0,
                              exposingTask: exception_mask_t(EXC_MASK_BAD_ACCESS))
        }
        let accepted = InheritedExceptionPorts.removeAll()
        let outcome = Outcome(inherited: inherited, remaining: InheritedExceptionPorts.current(),
                              removalAccepted: accepted, ipcPolicy: MachIPCPolicy.current())
        recorded = outcome
        return outcome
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
    /// clean, the masks found at launch and now, the kernel's Mach IPC
    /// policy: `ipc_policy` (the raw bits), `ipc_policy_relaxed`,
    /// `ipc_policy_version` (the enhanced level, 0 to 3, absent when the
    /// policy is not enhanced) and `platform_restrictions` (level 1 or later,
    /// not relaxed), `process_integrity_problems`, the raw values of
    /// `ProcessIntegrity.Reading.problems` now (empty when there are none),
    /// and the launch constraints of the image the kernel validated for this
    /// process (`LaunchConstraints`, omitted when unreadable). No
    /// `ipc_policy` key: this macOS does not report it. No
    /// `inherited_exposing_*` keys: the handlers at launch were not read.
    /// Keys are sorted; `abort-after-startup.c`, the worker's `run.sh` and
    /// `scripts/check-platform-restrictions.sh` match on that order.
    public static func report() -> String {
        let recorded = outcome
        return record(outcome: recorded, now: recorded?.remaining ?? InheritedExceptionPorts.current(),
                      ipcPolicy: recorded?.ipcPolicy ?? MachIPCPolicy.current(), integrity: ProcessIntegrity.current(),
                      launchConstraints: LaunchConstraints.current)
    }

    /// `report()` from given readings: the outcome of `applyAtLaunch()` (nil
    /// when it did not run), the handlers now, the policy, the integrity facts
    /// and the launch constraints (nil when unread).
    public static func record(outcome recorded: Outcome?, now: InheritedExceptionPorts.Handlers?, ipcPolicy policy: UInt32?,
                              integrity: ProcessIntegrity.Reading,
                              launchConstraints constraints: LaunchConstraints? = nil) -> String {
        var fields: [String: Any] = [
            "applied": recorded != nil,
            "clean": recorded?.isClean ?? false,
            "platform_restrictions": MachIPCPolicy.isPlatformRestricted(policy),
            "process_integrity_problems": integrity.problems.map(\.rawValue),
        ]
        if let policy {
            fields["ipc_policy"] = Int(policy)
            fields["ipc_policy_relaxed"] = MachIPCPolicy.isRelaxed(policy)
            if let version = MachIPCPolicy.enhancedVersion(policy) { fields["ipc_policy_version"] = version }
        }
        if let inherited = recorded?.inherited {
            fields["inherited_task"] = Int(inherited.task)
            fields["inherited_thread"] = Int(inherited.thread)
            fields["inherited_exposing_task"] = Int(inherited.exposingTask)
            fields["inherited_exposing_thread"] = Int(inherited.exposingThread)
        }
        if let now {
            fields["remaining_task"] = Int(now.task)
            fields["remaining_thread"] = Int(now.thread)
        }
        if let constraints {
            fields["launch_constraints"] = constraints.names
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: Outcome?
}
