import Darwin
import Foundation

@_silgen_name("ptrace")
private func ptraceRaw(_ request: CInt, _ pid: pid_t, _ addr: UnsafeMutableRawPointer?, _ data: CInt) -> CInt

enum WorkerProcessHardening {
    private static let dangerousPrefixes = ["DYLD_", "METAL_", "MTL_", "Malloc"]
    private static let dangerousNames: Set<String> = [
        "LD_PRELOAD", "NSZombieEnabled", "OBJC_DEBUG_POOL_ALLOCATION",
        "CFNETWORK_DIAGNOSTICS", "SSLKEYLOGFILE", "XBS_IS_CHROOTED",
    ]

    static func scrubEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        remove: (String) -> Void = { _ = unsetenv($0) }
    ) {
        for name in environment.keys where dangerousNames.contains(name) || dangerousPrefixes.contains(where: name.hasPrefix) {
            remove(name)
        }
    }

    static func disableCoreDumps(
        setLimit: (inout rlimit) -> CInt = { setrlimit(RLIMIT_CORE, &$0) },
        getLimit: (inout rlimit) -> CInt = { getrlimit(RLIMIT_CORE, &$0) }
    ) throws {
        var zero = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setLimit(&zero) == 0 else { throw WorkerFailure.invalid("could not disable core dumps (RLIMIT_CORE)") }
        var actual = rlimit(rlim_cur: 0, rlim_max: 0)
        guard getLimit(&actual) == 0, actual.rlim_cur == 0, actual.rlim_max == 0 else {
            throw WorkerFailure.invalid("could not verify core dumps are disabled (RLIMIT_CORE)")
        }
    }

    static let fatalCrashSignals = [SIGABRT, SIGILL, SIGQUIT, SIGSYS, SIGTRAP, SIGSEGV, SIGBUS, SIGFPE, SIGXCPU, SIGXFSZ]
    private static let stackSize = max(64 * 1024, Int(SIGSTKSZ))
    // Process-lifetime storage for the startup thread's alternate signal stack.
    nonisolated(unsafe) private static let crashStack = UnsafeMutableRawPointer.allocate(byteCount: stackSize, alignment: 16)

    static func installFatalCrashExitHandler() throws {
        var stack = stack_t(ss_sp: crashStack, ss_size: stackSize, ss_flags: 0)
        guard sigaltstack(&stack, nil) == 0 else { throw WorkerFailure.invalid("could not install the fatal signal stack") }
        var action = sigaction()
        action.__sigaction_u.__sa_handler = { signal in Darwin._exit(128 + signal) }
        sigemptyset(&action.sa_mask)
        action.sa_flags = SA_ONSTACK
        for signal in fatalCrashSignals {
            guard sigaction(signal, &action, nil) == 0 else {
                throw WorkerFailure.invalid("could not install the fatal crash exit handler for signal \(signal)")
            }
        }
    }

    static func denyDebuggerAttachment(denyAttach: () -> CInt = { ptraceRaw(31, 0, nil, 0) }) throws {
        guard denyAttach() == 0 else { throw WorkerFailure.invalid("could not deny debugger attachment (PT_DENY_ATTACH)") }
    }

    static func applyForServing(enforced: Bool) throws {
        scrubEnvironment()
        try disableCoreDumps()
        try installFatalCrashExitHandler()
        if enforced { try denyDebuggerAttachment() }
    }
}
