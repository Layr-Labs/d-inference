import DarkbloomTaskPortGuardCore
import Foundation
import os

private let taskPortGuardLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

extension ProviderLoop {
    /// How often serving looks at the guard's heartbeat.
    internal static let taskPortGuardWatchInterval: Duration = .seconds(5)

    /// Starts the guard's heartbeat link for network serving. A release build
    /// reads the installed guard; a debug build uses only a test's monitor
    /// (`setTaskPortGuardForTesting`), never its host's.
    internal func startTaskPortGuard() {
        #if !DEBUG
        taskPortGuard = TaskPortGuardMonitor.live()
        #endif
        guard let monitor = taskPortGuard else { return }
        monitor.start()
        let detail = monitor.status().detail
        taskPortGuardLogger.notice("Task port guard: \(detail, privacy: .public)")
    }

    internal func stopTaskPortGuard() {
        taskPortGuardWatch?.cancel()
        taskPortGuardWatch = nil
        taskPortGuard?.stop()
    }

    /// Asked before each coordinator connection attempt: a required guard
    /// without its heartbeat fails the attempt (`TaskPortGuardMissing`), and
    /// the client tries again later.
    internal func requireTaskPortGuardBeforeConnecting() throws {
        guard let monitor = taskPortGuard else { return }
        let status = monitor.status()
        guard status.refusesServing else { return }
        let detail = status.detail
        taskPortGuardLogger.error("Not connecting: the task port guard is required. \(detail, privacy: .public)")
        throw TaskPortGuardMissing(reason: detail)
    }

    /// While serving: when the required guard's heartbeat stops, admission
    /// closes and the connection ends once accepted work has finished
    /// (`requestPlannedReconnect`). Its next connection waits for the
    /// heartbeat (`requireTaskPortGuardBeforeConnecting`).
    internal func watchTaskPortGuard() {
        guard let monitor = taskPortGuard, taskPortGuardWatch == nil else { return }
        taskPortGuardWatch = Task { [weak self] in
            var refusing = false
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.taskPortGuardWatchInterval)
                let status = monitor.status()
                if status.refusesServing, !refusing { await self?.taskPortGuardLost(status) }
                refusing = status.refusesServing
            }
        }
    }

    private func taskPortGuardLost(_ status: TaskPortGuardStatus) {
        let detail = status.detail
        taskPortGuardLogger.error("Task port guard lost while serving: \(detail, privacy: .public). Admission closes.")
        requestPlannedReconnect()
    }
}
