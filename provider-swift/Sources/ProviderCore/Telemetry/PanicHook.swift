import DarkbloomProcessHardening
import Darwin
import Foundation

public enum PanicHook {
    private static let installLock = NSLock()
    private nonisolated(unsafe) static var standardSignalsInstalled: Bool?
    private nonisolated(unsafe) static var suppressingCrashReports = false

    /// Installs fatal signal and uncaught-exception handlers. Crash-report
    /// suppression can replace the standard handlers for the life of the process.
    @discardableResult
    public static func install(suppressCrashReports: Bool = false) -> (signalsInstalled: Bool, altStackInstalled: Bool) {
        installLock.withLock {
            if suppressCrashReports || suppressingCrashReports {
                let result = CrashSignalSuppression.install()
                if !suppressingCrashReports {
                    NSSetUncaughtExceptionHandler { _ in
                        let marker: StaticString = "darkbloom: uncaught Objective-C exception\n"
                        _ = Darwin.write(STDERR_FILENO, marker.utf8Start, marker.utf8CodeUnitCount)
                        Darwin._exit(128 + SIGABRT)
                    }
                    suppressingCrashReports = true
                }
                return (result.signalsInstalled, result.altStackInstalled)
            }
            if let standardSignalsInstalled { return (standardSignalsInstalled, false) }

            // SIGINT and SIGTERM are reserved for graceful shutdown.
            var action = sigaction()
            action.__sigaction_u.__sa_handler = panicSignalHandler
            action.sa_flags = SA_RESTART
            sigemptyset(&action.sa_mask)
            var installed = true
            for signo in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE] {
                if sigaction(signo, &action, nil) != 0 { installed = false }
            }
            NSSetUncaughtExceptionHandler { _ in
                // Exception reasons can embed request values.
                recordPanic(kind: "uncaught_exception", message: "uncaught Objective-C exception")
            }
            standardSignalsInstalled = installed
            return (installed, false)
        }
    }
}

// MARK: - Signal handler

/// C-callable signal handler. Must be `@convention(c)` and only call
/// async-signal-safe functions in principle. We format a Swift string here --
/// technically unsafe -- but the alternative is a silent crash.
private func panicSignalHandler(_ signo: Int32) {
    let name: String
    switch signo {
    case SIGSEGV: name = "SIGSEGV"
    case SIGBUS:  name = "SIGBUS"
    case SIGILL:  name = "SIGILL"
    case SIGABRT: name = "SIGABRT"
    case SIGFPE:  name = "SIGFPE"
    default:      name = "signal_\(signo)"
    }

    recordPanic(kind: "signal", message: name)

    // Restore the default handler and re-raise so the process exits with the
    // real status and Apple's CrashReporter still gets to write its report.
    signal(signo, SIG_DFL)
    raise(signo)
}

// MARK: - Recording

private func recordPanic(kind: String, message: String) {
    // Best-effort fixed marker on stderr so the launchd log captures it next to
    //    any `darkbloom logs --watch` viewer.
    let line = "\(panicISO8601Now()) FATAL panic kind=\(kind) message=\(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func panicISO8601Now() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date())
}
