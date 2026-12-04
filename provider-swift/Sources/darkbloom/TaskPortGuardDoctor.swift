import DarkbloomTaskPortGuardCore
import ProviderCore

/// `doctor`'s reading of the task port guard: the installed guard and one
/// heartbeat, judged as the serving gate judges them.
struct TaskPortGuardReading: Equatable {
    let installation: TaskPortGuardInstallation
    let status: TaskPortGuardStatus

    static func live(enforced: Bool = ServiceLaunchCheck.enforcedInThisBuild) -> TaskPortGuardReading {
        let installation = TaskPortGuardInstallation.read()
        let probe = installation == .absent ? (heartbeat: nil, failure: nil) : TaskPortGuardLink.probe()
        return TaskPortGuardReading(
            installation: installation,
            status: TaskPortGuardGate.evaluate(installation: installation, heartbeat: probe.heartbeat,
                                               failure: probe.failure, enforced: enforced))
    }
}

/// Passes while the guard is active or not required. A guard that is
/// required and missing fails where this Mac serves Darkbloom; an entitled
/// guard that a debug build only reports warns.
func taskPortGuardCheck(_ reading: TaskPortGuardReading, servesDarkbloom: Bool) -> DoctorCheck {
    let status: CheckStatus
    switch reading.status {
    case .active:
        status = .pass
    case .off:
        status = reading.installation == .absent || reading.installation == .withoutEntitlement ? .pass : .warn
    case .refused:
        status = servesDarkbloom ? .fail : .warn
    }
    return DoctorCheck(name: "task port guard", status: status, detail: reading.status.detail)
}
