import Darwin
import Foundation

public enum CrashSignalSuppression {
    public static let fatalCrashSignals: [Int32] = [
        SIGABRT, SIGILL, SIGQUIT, SIGSYS, SIGTRAP, SIGSEGV, SIGBUS, SIGFPE, SIGXCPU, SIGXFSZ,
    ]

    public struct Result: Sendable {
        public let signalsInstalled: Bool
        public let altStackInstalled: Bool
    }

    private static let stackLock = NSLock()
    private static let stackKey: pthread_key_t? = {
        var key = pthread_key_t()
        return pthread_key_create(&key, releaseAlternateSignalStack) == 0 ? key : nil
    }()

    /// Alternate signal stacks are configured per thread.
    public static func installAlternateSignalStack() -> Bool {
        stackLock.withLock {
            let size = max(Int(SIGSTKSZ), 65_536)
            var current = stack_t()
            guard sigaltstack(nil, &current) == 0 else { return false }
            if current.ss_flags & SS_DISABLE == 0, current.ss_size >= size { return true }
            guard let key = stackKey, pthread_getspecific(key) == nil, let memory = malloc(size) else { return false }
            guard pthread_setspecific(key, memory) == 0 else {
                free(memory)
                return false
            }
            var stack = stack_t(ss_sp: memory, ss_size: size, ss_flags: 0)
            guard sigaltstack(&stack, nil) == 0 else {
                if pthread_setspecific(key, nil) == 0 { free(memory) }
                return false
            }
            return true
        }
    }

    @discardableResult
    public static func install() -> Result {
        let altStackInstalled = installAlternateSignalStack()
        var action = sigaction()
        action.__sigaction_u.__sa_handler = suppressCrashSignal
        action.sa_flags = altStackInstalled ? SA_ONSTACK : 0
        var signalsInstalled = sigfillset(&action.sa_mask) == 0
        for signal in fatalCrashSignals {
            if sigaction(signal, &action, nil) != 0 { signalsInstalled = false }
        }
        return Result(signalsInstalled: signalsInstalled, altStackInstalled: altStackInstalled)
    }
}

private func releaseAlternateSignalStack(_ memory: UnsafeMutableRawPointer) {
    var current = stack_t()
    guard sigaltstack(nil, &current) == 0 else { return }
    if current.ss_sp == memory, current.ss_flags & SS_DISABLE == 0 {
        // The thread can still receive signals during its remaining TLS teardown.
        // Darwin validates the stack size even when disabling it.
        current.ss_flags = SS_DISABLE
        guard sigaltstack(&current, nil) == 0 else { return }
    }
    free(memory)
}

private func suppressCrashSignal(_ signo: Int32) {
    let marker: StaticString
    switch signo {
    case SIGABRT: marker = "darkbloom: fatal SIGABRT\n"
    case SIGILL: marker = "darkbloom: fatal SIGILL\n"
    case SIGQUIT: marker = "darkbloom: fatal SIGQUIT\n"
    case SIGSYS: marker = "darkbloom: fatal SIGSYS\n"
    case SIGTRAP: marker = "darkbloom: fatal SIGTRAP\n"
    case SIGSEGV: marker = "darkbloom: fatal SIGSEGV\n"
    case SIGBUS: marker = "darkbloom: fatal SIGBUS\n"
    case SIGFPE: marker = "darkbloom: fatal SIGFPE\n"
    case SIGXCPU: marker = "darkbloom: fatal SIGXCPU\n"
    case SIGXFSZ: marker = "darkbloom: fatal SIGXFSZ\n"
    default: marker = "darkbloom: fatal signal\n"
    }
    _ = Darwin.write(STDERR_FILENO, marker.utf8Start, marker.utf8CodeUnitCount)
    Darwin._exit(128 + signo)
}
