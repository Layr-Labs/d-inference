import Foundation

/// Which task port a request asks for: control (`ES_EVENT_TYPE_AUTH_GET_TASK`)
/// or read (`ES_EVENT_TYPE_AUTH_GET_TASK_READ`).
public enum TaskPortKind: String, Sendable, Equatable, CaseIterable {
    case control
    case read
}

/// How the requester reaches the port (`es_get_task_type_t`).
public enum TaskPortAcquisition: Sendable, Equatable {
    /// `task_for_pid` / `task_read_for_pid`: the requester names a pid.
    case byPID
    /// `processor_set_tasks` and similar: a set of task ports.
    case exposed
    /// `task_identity_token_get_task_port`: the target created the identity
    /// token and handed it over itself, as a system framework's daemon asks
    /// of a process it serves.
    case identityToken
    /// A message older than version 5 carries no acquisition type.
    case unknown
}

/// One side of a request, as Endpoint Security describes it (`es_process_t`):
/// the kernel's code-signing facts, not anything the process says itself.
public struct TaskPortProcess: Sendable, Equatable {
    public var pid: Int32
    /// The audit token's pid version, so a reused pid is a different process.
    public var pidVersion: Int32
    public var teamID: String?
    public var signingID: String?
    public var isPlatformBinary: Bool

    public init(pid: Int32, pidVersion: Int32, teamID: String?, signingID: String?, isPlatformBinary: Bool) {
        self.pid = pid
        self.pidVersion = pidVersion
        self.teamID = teamID
        self.signingID = signingID
        self.isPlatformBinary = isPlatformBinary
    }
}

public struct TaskPortRequest: Sendable, Equatable {
    public var kind: TaskPortKind
    public var acquisition: TaskPortAcquisition
    public var source: TaskPortProcess
    public var target: TaskPortProcess

    public init(kind: TaskPortKind, acquisition: TaskPortAcquisition, source: TaskPortProcess, target: TaskPortProcess) {
        self.kind = kind
        self.acquisition = acquisition
        self.source = source
        self.target = target
    }
}

/// The answer to one authorization event, and whether the kernel may cache it.
/// Both events cache by (requester executable, target executable).
public struct TaskPortDecision: Sendable, Equatable {
    public let allow: Bool
    public let cache: Bool

    public static let allowAndCache = TaskPortDecision(allow: true, cache: true)
    public static let allowOnce = TaskPortDecision(allow: true, cache: false)
    public static let deny = TaskPortDecision(allow: false, cache: false)
}

/// The guard's decision: another process asking for a protected process's
/// control or read port by pid (or as part of a set) is denied. Everything
/// else is allowed at once.
public struct TaskPortGuardPolicy: Sendable, Equatable {
    public let teamID: String
    public let protectedSigningIDs: Set<String>

    public init(teamID: String, protectedSigningIDs: Set<String>) {
        self.teamID = teamID
        self.protectedSigningIDs = protectedSigningIDs
    }

    /// A protected process carries Darkbloom's team ID and one of the
    /// protected signing identifiers. A platform binary never is: Apple's
    /// code has no team ID of ours.
    public func protects(_ process: TaskPortProcess) -> Bool {
        guard !process.isPlatformBinary, process.teamID == teamID, let signingID = process.signingID else {
            return false
        }
        return protectedSigningIDs.contains(signingID)
    }

    public func decide(_ request: TaskPortRequest) -> TaskPortDecision {
        // Another target's answer depends only on the target's executable, which is the cache key's second half.
        guard protects(request.target) else { return .allowAndCache }
        // A process asking for its own port. Not cached: the key can't tell this process from another instance of
        // the same executable.
        if request.source.pid == request.target.pid, request.source.pidVersion == request.target.pidVersion {
            return .allowOnce
        }
        // The target gave its identity token away itself, as it does to a system framework's daemon that serves it.
        if request.acquisition == .identityToken { return .allowOnce }
        // Never cached, so the self exception above is asked each time.
        return .deny
    }
}
