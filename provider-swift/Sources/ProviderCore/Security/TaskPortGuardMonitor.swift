import DarkbloomTaskPortGuardCore
import Foundation

/// What this provider knows of the task port guard: the installed guard, read
/// once from its signature, and the guard's heartbeat over a link kept open
/// while serving. `status()` is the serving gate's answer
/// (`TaskPortGuardGate`).
public final class TaskPortGuardMonitor: Sendable {
    public let installation: TaskPortGuardInstallation
    public let enforced: Bool
    private let link: TaskPortGuardLink?

    /// `link`: nil when no guard is installed, so nothing connects.
    public init(installation: TaskPortGuardInstallation, enforced: Bool, link: TaskPortGuardLink?) {
        self.installation = installation
        self.enforced = enforced
        self.link = link
    }

    /// The installed guard and the live heartbeat socket. The guard is
    /// enforced only in a release build (`ServiceLaunchCheck.enforcedInThisBuild`).
    public static func live(enforced: Bool = ServiceLaunchCheck.enforcedInThisBuild) -> TaskPortGuardMonitor {
        let installation = TaskPortGuardInstallation.read()
        return TaskPortGuardMonitor(installation: installation, enforced: enforced,
                                    link: installation == .absent ? nil : TaskPortGuardLink())
    }

    public func start() { link?.start() }
    public func stop() { link?.stop() }

    public func status() -> TaskPortGuardStatus {
        TaskPortGuardGate.evaluate(installation: installation, heartbeat: link?.heartbeat(),
                                   failure: link?.lastFailure(), enforced: enforced)
    }
}

/// Thrown before a coordinator connection while the guard is required and
/// missing: the attempt fails before it connects, so nothing registers, and
/// the client tries again with its usual backoff.
public struct TaskPortGuardMissing: LocalizedError, Equatable {
    public let reason: String

    public var errorDescription: String? {
        "Darkbloom serving waits for the task port guard: \(reason)"
    }
}
