import DarkbloomTaskPortGuardCore
import EndpointSecurity
import Foundation
import OSLog

/// Denials since the guard started, by port kind.
final class TaskPortGuardCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var control: UInt64 = 0
    private var read: UInt64 = 0

    func record(_ kind: TaskPortKind) {
        lock.withLock {
            switch kind {
            case .control: control &+= 1
            case .read: read &+= 1
            }
        }
    }

    var snapshot: (control: UInt64, read: UInt64) { lock.withLock { (control, read) } }
}

/// The Endpoint Security client: subscribed to the authorization events for a
/// task control port and a task read port, answering each with
/// `TaskPortGuardPolicy`. No target path muting: Endpoint Security matches a
/// target path as VFS sees it, and a protected executable selected by a path
/// that didn't match would lose its events without notice. Every other target
/// is allowed with the kernel's cache instead, which both events key by
/// (requester executable, target executable).
final class TaskPortGuardEndpointSecurity: @unchecked Sendable {
    private let logger = Logger(subsystem: "io.darkbloom.task-port-guard", category: "es")
    private let policy: TaskPortGuardPolicy
    private let counters: TaskPortGuardCounters
    private var client: OpaquePointer?

    init(policy: TaskPortGuardPolicy, counters: TaskPortGuardCounters) {
        self.policy = policy
        self.counters = counters
    }

    func start() -> EndpointSecurityState {
        var created: OpaquePointer?
        let result = es_new_client(&created) { [policy, counters, logger] client, message in
            Self.answer(client: client, message: message, policy: policy, counters: counters, logger: logger)
        }
        switch result {
        case ES_NEW_CLIENT_RESULT_SUCCESS: break
        case ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED: return .notEntitled
        case ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED: return .notPermitted
        case ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED: return .notPrivileged
        default: return .unavailable
        }
        guard let created else { return .unavailable }
        let events = [ES_EVENT_TYPE_AUTH_GET_TASK, ES_EVENT_TYPE_AUTH_GET_TASK_READ]
        guard es_subscribe(created, events, UInt32(events.count)) == ES_RETURN_SUCCESS else {
            es_delete_client(created)
            return .unavailable
        }
        client = created
        return .active
    }

    private static func answer(client: OpaquePointer, message: UnsafePointer<es_message_t>,
                               policy: TaskPortGuardPolicy, counters: TaskPortGuardCounters, logger: Logger) {
        guard let request = request(message) else {
            // An event this client didn't subscribe to; allowed so nothing waits on it.
            es_respond_auth_result(client, message, ES_AUTH_RESULT_ALLOW, false)
            return
        }
        let decision = policy.decide(request)
        es_respond_auth_result(client, message, decision.allow ? ES_AUTH_RESULT_ALLOW : ES_AUTH_RESULT_DENY,
                               decision.cache)
        guard !decision.allow else { return }
        counters.record(request.kind)
        // The requester's signing identifier only, so a system service that needs the port can be told apart.
        let requester = request.source.signingID ?? "unsigned"
        logger.notice(
            "denied a \(request.kind.rawValue, privacy: .public) port request for the provider from \(requester, privacy: .public)")
    }

    static func request(_ message: UnsafePointer<es_message_t>) -> TaskPortRequest? {
        let event = message.pointee
        let kind: TaskPortKind
        let target: es_process_t
        let type: es_get_task_type_t?
        // The acquisition type is in messages from version 5.
        let typed = event.version >= 5
        switch event.event_type {
        case ES_EVENT_TYPE_AUTH_GET_TASK:
            kind = .control
            target = event.event.get_task.target.pointee
            type = typed ? event.event.get_task.type : nil
        case ES_EVENT_TYPE_AUTH_GET_TASK_READ:
            kind = .read
            target = event.event.get_task_read.target.pointee
            type = typed ? event.event.get_task_read.type : nil
        default:
            return nil
        }
        return TaskPortRequest(kind: kind, acquisition: acquisition(type),
                               source: process(event.process.pointee), target: process(target))
    }

    private static func acquisition(_ type: es_get_task_type_t?) -> TaskPortAcquisition {
        switch type {
        case ES_GET_TASK_TYPE_TASK_FOR_PID?: return .byPID
        case ES_GET_TASK_TYPE_EXPOSE_TASK?: return .exposed
        case ES_GET_TASK_TYPE_IDENTITY_TOKEN?: return .identityToken
        default: return .unknown
        }
    }

    private static func process(_ process: es_process_t) -> TaskPortProcess {
        TaskPortProcess(pid: audit_token_to_pid(process.audit_token),
                        pidVersion: audit_token_to_pidversion(process.audit_token),
                        teamID: string(process.team_id), signingID: string(process.signing_id),
                        isPlatformBinary: process.is_platform_binary)
    }

    private static func string(_ token: es_string_token_t) -> String? {
        guard token.length > 0, let data = token.data else { return nil }
        return data.withMemoryRebound(to: UInt8.self, capacity: token.length) {
            String(decoding: UnsafeBufferPointer(start: $0, count: token.length), as: UTF8.self)
        }
    }
}
