import Foundation
import IOKit.pwr_mgt

private let messageCanSystemSleep = natural_t(0xe000_0270)
private let messageSystemWillSleep = natural_t(0xe000_0280)

public enum HibernateModePosture: Sendable, Equatable {
    case safeMemoryOnly
    case hibernationImageEnabled(mode: Int)
    case unknown

    public var writesRAMToDiskOnSleep: Bool { self != .safeMemoryOnly }

    public static func parse(pmsetOutput: String) -> HibernateModePosture {
        let settings = pmsetOutput.split(whereSeparator: \.isNewline).compactMap { line -> [Substring]? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.first == "hibernatemode" ? fields : nil
        }
        guard settings.count == 1, settings[0].count == 2,
            let mode = Int(settings[0][1]), mode >= 0 else { return .unknown }
        return mode == 0 ? .safeMemoryOnly : .hibernationImageEnabled(mode: mode)
    }

    public static func current() -> HibernateModePosture {
        current {
            try BoundedProcess.runCapturingStandardOutput(
                URL(fileURLWithPath: "/usr/bin/pmset"), arguments: ["-g"], timeout: 2)
        }
    }

    public static func current(runner: () throws -> Data) -> HibernateModePosture {
        guard let output = try? runner(), let text = String(data: output, encoding: .utf8) else { return .unknown }
        return parse(pmsetOutput: text)
    }
}

/// Runs the release callback before acknowledging the system's sleep request.
final class SystemSleepRelease: @unchecked Sendable {
    private let lock = NSLock()
    private var registration: Registration?

    init(onWillSleep: @escaping @Sendable () -> Void) {
        registration = Registration(onWillSleep: onWillSleep)
    }

    deinit { cancel() }

    func cancel() {
        let former = lock.withLock {
            let former = registration
            registration = nil
            return former
        }
        former?.cancel()
    }

    func triggerWillSleepForTesting() {
        let callback = lock.withLock { registration?.onWillSleep }
        callback?()
    }

    private final class Registration: @unchecked Sendable {
        let onWillSleep: @Sendable () -> Void
        let queue = DispatchQueue(label: "dev.darkbloom.system-sleep-release")
        var rootPort: io_connect_t = 0
        var notificationPort: IONotificationPortRef?
        var notifier: io_object_t = 0

        init(onWillSleep: @escaping @Sendable () -> Void) {
            self.onWillSleep = onWillSleep
            rootPort = IORegisterForSystemPower(
                Unmanaged.passUnretained(self).toOpaque(), &notificationPort, Self.callback, &notifier)
            if let notificationPort { IONotificationPortSetDispatchQueue(notificationPort, queue) }
        }

        // The actor may cancel while the callback is waiting for actor teardown.
        // Retain the registration until its queue can finish that acknowledgement.
        func cancel() {
            queue.async { [self] in
                if notifier != 0 { IODeregisterForSystemPower(&notifier) }
                if let notificationPort { IONotificationPortDestroy(notificationPort) }
                if rootPort != 0 { IOServiceClose(rootPort) }
                rootPort = 0
            }
        }

        private static let callback: IOServiceInterestCallback = { reference, _, message, argument in
            guard let reference else { return }
            let registration = Unmanaged<Registration>.fromOpaque(reference).takeUnretainedValue()
            guard registration.rootPort != 0 else { return }
            switch message {
            case messageSystemWillSleep:
                registration.onWillSleep()
                IOAllowPowerChange(registration.rootPort, Int(bitPattern: argument))
            case messageCanSystemSleep:
                IOAllowPowerChange(registration.rootPort, Int(bitPattern: argument))
            default:
                break
            }
        }
    }
}
