import Darwin

@_silgen_name("_NSGetEnviron")
private func _NSGetEnviron() -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>

@_silgen_name("ptrace")
private func ptrace(_ request: Int32, _ pid: pid_t, _ address: UnsafeMutableRawPointer?, _ data: Int32) -> Int32

/// Runs on the helper's entry thread before decoder code handles request media.
public enum HelperProcessHardening {
    public static func apply(denyAttach: Bool = true) throws {
        try apply(denyAttach: denyAttach, syscalls: Syscalls(), installSignals: installFatalCrashSignalSuppression)
    }

    public static func applyOrExit(as executable: String) {
        do {
            try apply(denyAttach: true)
        } catch {
            let message = Array("\(executable): \(error)\n".utf8)
            message.withUnsafeBytes { bytes in
                _ = Darwin.write(STDERR_FILENO, bytes.baseAddress, bytes.count)
            }
            Darwin._exit(EXIT_FAILURE)
        }
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case syscall(String, Int32)
        case coreDumpsEnabled

        var description: String {
            switch self {
            case let .syscall(operation, code):
                "\(operation) failed (errno \(code))"
            case .coreDumpsEnabled:
                "RLIMIT_CORE readback did not disable core dumps"
            }
        }
    }

    // Value-local syscall overrides let tests avoid changing the runner's
    // limits, signal handlers or debugger access.
    struct Syscalls {
        var environment = { _NSGetEnviron().pointee }
        var unsetEnvironment: (UnsafePointer<CChar>?) -> Int32 = Darwin.unsetenv
        var setLimit: (Int32, UnsafePointer<rlimit>?) -> Int32 = Darwin.setrlimit
        var getLimit: (Int32, UnsafeMutablePointer<rlimit>?) -> Int32 = Darwin.getrlimit
        var map: (UnsafeMutableRawPointer?, Int, Int32, Int32, Int32, off_t) -> UnsafeMutableRawPointer? = Darwin.mmap
        var unmap: (UnsafeMutableRawPointer?, Int) -> Int32 = Darwin.munmap
        var setSignalStack: (UnsafePointer<stack_t>?, UnsafeMutablePointer<stack_t>?) -> Int32 = Darwin.sigaltstack
        var fillSignalMask: (UnsafeMutablePointer<sigset_t>?) -> Int32 = Darwin.sigfillset
        var setSignalAction: (Int32, UnsafePointer<sigaction>?, UnsafeMutablePointer<sigaction>?) -> Int32 = {
            sigaction($0, $1, $2)
        }
        var trace: (Int32, pid_t, UnsafeMutableRawPointer?, Int32) -> Int32 = ptrace
    }

    static func apply(
        denyAttach: Bool, syscalls: Syscalls, installSignals: () throws(Failure) -> Void
    ) throws(Failure) {
        _ = try scrubDangerousEnvironment(syscalls: syscalls)
        try disableCoreDumpsAndVerify(syscalls: syscalls)
        try installSignals()
        if denyAttach {
            try denyDebuggerAttachment(syscalls: syscalls)
        }
    }

    static func scrubDangerousEnvironment(syscalls: Syscalls) throws(Failure) -> [String] {
        let exactNames = [
            "LD_PRELOAD", "NSZombieEnabled", "OBJC_DEBUG_POOL_ALLOCATION", "CFNETWORK_DIAGNOSTICS",
            "SSLKEYLOGFILE", "XBS_IS_CHROOTED", "MALLOC_PERMIT_INSANE_REQUESTS",
        ].map { Array($0.utf8CString) }
        let prefixes = ["DYLD_", "METAL_", "MTL_", "Malloc"].map { $0.utf8CString.dropLast() }
        var names: [[CChar]] = []
        var entry = syscalls.environment()
        while let item = entry?.pointee {
            if let separator = strchr(item, Int32(UInt8(ascii: "="))) {
                var name = Array(UnsafeBufferPointer(start: item, count: item.distance(to: separator)))
                name.append(0)
                if exactNames.contains(name) || prefixes.contains(where: { name.starts(with: $0) }) {
                    names.append(name)
                }
            }
            entry = entry?.advanced(by: 1)
        }

        // unsetenv may compact environ and invalidate entries. Keep each name
        // as C bytes so even a name with invalid UTF-8 is removed exactly.
        for name in names {
            guard name.withUnsafeBufferPointer({ syscalls.unsetEnvironment($0.baseAddress) }) == 0 else {
                throw .syscall("unsetenv", errno)
            }
        }
        return names.map { name in
            String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    static func disableCoreDumpsAndVerify(syscalls: Syscalls) throws(Failure) {
        var disabled = rlimit(rlim_cur: 0, rlim_max: 0)
        guard syscalls.setLimit(RLIMIT_CORE, &disabled) == 0 else {
            throw .syscall("setrlimit(RLIMIT_CORE)", errno)
        }
        // Require the readback to write both limits.
        var check = rlimit(rlim_cur: .max, rlim_max: .max)
        guard syscalls.getLimit(RLIMIT_CORE, &check) == 0 else {
            throw .syscall("getrlimit(RLIMIT_CORE)", errno)
        }
        guard check.rlim_cur == 0 && check.rlim_max == 0 else {
            throw .coreDumpsEnabled
        }
    }

    static func installFatalCrashSignalSuppression() throws(Failure) {
        try signalInstallation.get()
    }

    // Swift initializes this result once under its static initialization lock.
    // A failure stays fatal on repeat calls, including after partial installation.
    private static let signalInstallation = Result<Void, Failure> { () throws(Failure) in
        try registerFatalCrashSignalHandlers(syscalls: Syscalls())
    }

    static func registerFatalCrashSignalHandlers(syscalls: Syscalls) throws(Failure) {
        var action = sigaction()
        action.__sigaction_u.__sa_handler = { signal in
            Darwin._exit(128 &+ (signal & 0x7f))
        }
        action.sa_flags = SA_ONSTACK | SA_RESETHAND
        guard syscalls.fillSignalMask(&action.sa_mask) == 0 else {
            throw .syscall("sigfillset", errno)
        }

        let size = max(64 * 1024, Int(SIGSTKSZ))
        guard let memory = syscalls.map(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              memory != MAP_FAILED else {
            throw .syscall("mmap", errno)
        }
        var stack = stack_t(ss_sp: memory, ss_size: size, ss_flags: 0)
        guard syscalls.setSignalStack(&stack, nil) == 0 else {
            let code = errno
            _ = syscalls.unmap(memory, size)
            throw .syscall("sigaltstack", code)
        }
        // Once registered, the entry thread's stack must remain mapped until exit,
        // even if a later sigaction fails.
        for signal in [SIGABRT, SIGILL, SIGQUIT, SIGSYS, SIGTRAP, SIGSEGV, SIGBUS, SIGFPE, SIGXCPU, SIGXFSZ] {
            guard syscalls.setSignalAction(signal, &action, nil) == 0 else {
                throw .syscall("sigaction(\(signal))", errno)
            }
        }
    }

    static func denyDebuggerAttachment(syscalls: Syscalls) throws(Failure) {
        let denyAttach: Int32 = 31 // PT_DENY_ATTACH
        guard syscalls.trace(denyAttach, 0, nil, 0) == 0 else {
            throw .syscall("ptrace(PT_DENY_ATTACH)", errno)
        }
    }
}
