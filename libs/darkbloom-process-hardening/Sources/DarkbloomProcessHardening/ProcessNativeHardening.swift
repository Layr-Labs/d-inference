import Darwin
import Foundation

@_silgen_name("ptrace")
private func darkbloom_ptrace_raw(
    _ request: CInt,
    _ pid: pid_t,
    _ addr: UnsafeMutableRawPointer?,
    _ data: CInt
) -> CInt

/// Async-signal-safe crash handler installed for `SIGABRT`, `SIGSEGV`, `SIGBUS`,
/// `SIGILL`, `SIGTRAP`, and `SIGFPE`. Terminating immediately via `_exit(128 + sig)`
/// prevents macOS `ReportCrash` from writing `.ips` register crash reports to
/// `~/Library/Logs/DiagnosticReports/` (empirically verified to suppress `.ips`
/// register dumps even under forced `kill -ABRT` with `RLIMIT_CORE=0`).
///
/// MUST remain 100% async-signal-safe: no Swift allocations, no locks, no ObjC,
/// no stdio buffering — only the POSIX `_exit(2)` syscall.
private func sovereignCrashSignalExitHandler(_ signalNumber: Int32) {
    Darwin._exit(128 + signalNumber)
}

/// Low-level Darwin process hardening shared by every shipped executable
/// (`darkbloom`, `darkbloom-cluster-worker`, `darkbloom-enclave`, etc.).
public enum ProcessNativeHardening {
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

    /// Applies `ptrace(PT_DENY_ATTACH, 0, nil, 0)`.
    /// Returns `true` when the kernel accepted `PT_DENY_ATTACH`, or when it
    /// returned `EPERM` because `PT_DENY_ATTACH` was already applied and no
    /// debugger is currently attached (`P_TRACED == 0`).
    @discardableResult
    public static func applyDenyDebuggerAttachment() -> Bool {
        let ptDenyAttach: CInt = 31
        if darkbloom_ptrace_raw(ptDenyAttach, 0, nil, 0) == 0 {
            return true
        }
        return !isDebuggerAttached()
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

    /// Installs async-signal-safe `sigaction` handlers calling `_exit(128 + sig)`
    /// for every signal in `suppressedCrashSignals` (`SIGABRT`, `SIGSEGV`,
    /// `SIGBUS`, `SIGILL`, `SIGTRAP`, `SIGFPE`).
    ///
    /// Returns `true` iff every `sigaction` registration succeeded.
    @discardableResult
    public static func installCrashSignalSuppression() -> Bool {
        var allInstalled = true
        for sig in suppressedCrashSignals {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = sovereignCrashSignalExitHandler
            sigfillset(&action.sa_mask)
            action.sa_flags = 0
            if sigaction(sig, &action, nil) != 0 {
                allInstalled = false
            }
        }
        return allInstalled
    }
}
