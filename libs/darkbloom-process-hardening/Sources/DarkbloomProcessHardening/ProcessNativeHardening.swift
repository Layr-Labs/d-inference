import Darwin
import Foundation

// `<sys/ptrace.h>` is omitted from the Darwin Swift module umbrella header,
// matching `AntiDebug.swift`'s raw syscall declaration.
@_silgen_name("ptrace")
private func darkbloom_ptrace_raw(
    _ request: CInt,
    _ pid: pid_t,
    _ addr: UnsafeMutableRawPointer?,
    _ data: CInt
) -> CInt

/// Async-signal-safe crash handler installed for `SIGABRT`, `SIGSEGV`, `SIGBUS`,
/// `SIGILL`, `SIGTRAP`, and `SIGFPE` in Sovereign Serving Mode.
///
/// Terminating immediately via `_exit(128 + sig)` prevents macOS `ReportCrash`
/// from writing `.ips` register crash reports. Before `_exit`, writes a fixed
/// static ASCII marker to `STDERR_FILENO` via raw `write(2)` so launchd logs
/// still record that a sovereign crash occurred without leaking registers or
/// heap state.
///
/// Note: `sigaltstack` is per-thread on POSIX/Darwin, so `SA_ONSTACK` covers
/// stack-overflow `SIGSEGV` on threads that installed an alternate stack.
/// Kernel Mach exceptions (`EXC_GUARD` / `EXC_RESOURCE`) are handled at the
/// Mach exception-port layer (`InheritedExceptionPorts`), not POSIX signals.
///
/// MUST remain 100% async-signal-safe: only raw `write(2)` + `_exit(2)`.
private func sovereignCrashSignalExitHandler(_ signalNumber: Int32) {
    let msg: StaticString = "FATAL sovereign_signal_exit\n"
    _ = Darwin.write(STDERR_FILENO, msg.utf8Start, msg.utf8CodeUnitCount)
    Darwin._exit(128 + signalNumber)
}

/// Low-level Darwin process hardening applied ONLY when Sovereign Serving Mode
/// activates (keeping non-sovereign crash diagnostics, `FatalCrashReport`,
/// `darkbloom report`, lldb/Instruments, and cluster supervisor `.uncaughtSignal`
/// semantics 100% intact).
public enum ProcessNativeHardening {
    /// Result of calling `ptrace(PT_DENY_ATTACH, 0, nil, 0)`.
    public struct DenyAttachResult: Equatable, Sendable {
        public let succeeded: Bool
        public let errnoValue: Int32

        public init(succeeded: Bool, errnoValue: Int32) {
            self.succeeded = succeeded
            self.errnoValue = errnoValue
        }
    }

    /// Signals whose default macOS disposition triggers `ReportCrash` `.ips`
    /// register dumps.
    public static let suppressedCrashSignals: [Int32] = [
        SIGABRT,
        SIGSEGV,
        SIGBUS,
        SIGILL,
        SIGTRAP,
        SIGFPE,
    ]

    private static let altStackLock = NSLock()
    /// Process-lifetime alternate signal stack for `SA_ONSTACK` handlers.
    nonisolated(unsafe) private static var altStackMemory: UnsafeMutableRawPointer?

    /// Applies `ptrace(PT_DENY_ATTACH, 0, nil, 0)` and reports the real syscall
    /// outcome and `errno` (never masking failures as success).
    @discardableResult
    public static func applyDenyDebuggerAttachment() -> DenyAttachResult {
        let ptDenyAttach: CInt = 31
        errno = 0
        let rc = darkbloom_ptrace_raw(ptDenyAttach, 0, nil, 0)
        if rc == 0 {
            return DenyAttachResult(succeeded: true, errnoValue: 0)
        }
        return DenyAttachResult(succeeded: false, errnoValue: errno)
    }

    /// Queries the kernel for `P_TRACED` on this process via `sysctl`.
    public static func isDebuggerAttached() -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else {
            return false
        }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    /// Sets `RLIMIT_CORE` soft and hard limits to `0`.
    @discardableResult
    public static func disableCoreDumps() -> Bool {
        var zero = rlimit(rlim_cur: 0, rlim_max: 0)
        return setrlimit(RLIMIT_CORE, &zero) == 0
    }

    /// Installs a dedicated `sigaltstack` (`max(SIGSTKSZ, 65536)` bytes) on the
    /// calling thread so `SA_ONSTACK` crash handlers can execute even after a
    /// stack-overflow `SIGSEGV`. Idempotent.
    @discardableResult
    public static func installAlternateSignalStack() -> Bool {
        altStackLock.lock()
        defer { altStackLock.unlock() }
        let stackSize = max(Int(SIGSTKSZ), 65_536)
        let buffer: UnsafeMutableRawPointer
        if let existing = altStackMemory {
            buffer = existing
        } else {
            buffer = UnsafeMutableRawPointer.allocate(byteCount: stackSize, alignment: 16)
            altStackMemory = buffer
        }
        var stack = stack_t()
        stack.ss_sp = buffer
        stack.ss_size = stackSize
        stack.ss_flags = 0
        return sigaltstack(&stack, nil) == 0
    }

    /// Installs `SA_ONSTACK` async-signal-safe `sigaction` handlers calling
    /// `_exit(128 + sig)` for every signal in `suppressedCrashSignals`
    /// (`SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGTRAP`, `SIGFPE`).
    ///
    /// Returns `(allSignalsInstalled, altStackInstalled)`.
    @discardableResult
    public static func installCrashSignalSuppression() -> (signalsInstalled: Bool, altStackInstalled: Bool) {
        let altStackOK = installAlternateSignalStack()
        var allInstalled = true
        for sig in suppressedCrashSignals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = sovereignCrashSignalExitHandler
            sigfillset(&action.sa_mask)
            action.sa_flags = altStackOK ? SA_ONSTACK : 0
            if sigaction(sig, &action, nil) != 0 {
                allInstalled = false
            }
        }
        return (allInstalled, altStackOK)
    }
}
