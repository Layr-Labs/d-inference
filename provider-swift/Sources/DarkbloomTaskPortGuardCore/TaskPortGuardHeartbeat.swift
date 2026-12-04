import Foundation

/// The guard's Endpoint Security client, as `es_new_client` and `es_subscribe`
/// left it.
public enum EndpointSecurityState: String, Codable, Sendable, Equatable {
    /// Subscribed to both authorization events.
    case active
    /// `ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED`: the binary lacks Apple's entitlement.
    case notEntitled = "not_entitled"
    /// `ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED`: the guard lacks Full Disk Access.
    case notPermitted = "not_permitted"
    /// `ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED`: not running as root.
    case notPrivileged = "not_privileged"
    /// Any other failure to create the client or subscribe.
    case unavailable
}

/// One heartbeat: what the guard's client is doing and how many requests it
/// has denied since it started. Counts only; never a process's contents.
public struct TaskPortGuardHeartbeat: Codable, Sendable, Equatable {
    public static let formatVersion = 1
    /// How often the guard sends one.
    public static let interval: TimeInterval = 5

    public var version: Int
    /// Increases by one per heartbeat on a connection, from 1.
    public var sequence: UInt64
    public var endpointSecurity: EndpointSecurityState
    public var deniedControl: UInt64
    public var deniedRead: UInt64

    public init(sequence: UInt64, endpointSecurity: EndpointSecurityState, deniedControl: UInt64 = 0,
                deniedRead: UInt64 = 0, version: Int = Self.formatVersion) {
        self.version = version
        self.sequence = sequence
        self.endpointSecurity = endpointSecurity
        self.deniedControl = deniedControl
        self.deniedRead = deniedRead
    }

    enum CodingKeys: String, CodingKey {
        case version
        case sequence
        case endpointSecurity = "endpoint_security"
        case deniedControl = "denied_control"
        case deniedRead = "denied_read"
    }
}

/// Heartbeats on the socket are one JSON object per line.
public enum TaskPortGuardHeartbeatCoding {
    /// A longer line is refused; a heartbeat is under 128 bytes.
    public static let maximumLineBytes = 512

    public static func encodeLine(_ heartbeat: TaskPortGuardHeartbeat) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(heartbeat)
        line.append(0x0A)
        return line
    }

    public static func decodeLine(_ line: Data) throws -> TaskPortGuardHeartbeat {
        guard line.count <= maximumLineBytes else { throw TaskPortGuardChannelError.lineTooLong }
        let heartbeat = try JSONDecoder().decode(TaskPortGuardHeartbeat.self, from: line)
        guard heartbeat.version == TaskPortGuardHeartbeat.formatVersion else {
            throw TaskPortGuardChannelError.unsupportedVersion(heartbeat.version)
        }
        return heartbeat
    }
}

/// Splits a byte stream into heartbeat lines, refusing a line that grows past
/// `TaskPortGuardHeartbeatCoding.maximumLineBytes` before its newline.
public struct TaskPortGuardLineBuffer: Sendable {
    private var pending = Data()

    public init() {}

    public mutating func append(_ bytes: Data) throws -> [Data] {
        pending.append(bytes)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            lines.append(Data(pending[pending.startIndex..<newline]))
            pending = Data(pending[pending.index(after: newline)...])
        }
        guard pending.count <= TaskPortGuardHeartbeatCoding.maximumLineBytes else {
            throw TaskPortGuardChannelError.lineTooLong
        }
        return lines
    }
}

/// The provider's record of the latest heartbeat on its connection. A
/// heartbeat counts only in sequence, and only until `staleAfter` passes
/// without the next.
public struct TaskPortGuardHeartbeatRecord: Sendable, Equatable {
    /// Three missed heartbeats.
    public static let defaultStaleAfter: TimeInterval = 3 * TaskPortGuardHeartbeat.interval

    public private(set) var latest: TaskPortGuardHeartbeat?
    public private(set) var receivedAt: TimeInterval?
    public let staleAfter: TimeInterval

    public init(staleAfter: TimeInterval = Self.defaultStaleAfter) {
        self.staleAfter = staleAfter
    }

    /// Records `heartbeat`, received at `now` (seconds on a clock that keeps
    /// counting through sleep). Throws when it does not follow the previous
    /// one on this connection.
    public mutating func accept(_ heartbeat: TaskPortGuardHeartbeat, at now: TimeInterval) throws {
        let expected = (latest?.sequence ?? 0) &+ 1
        guard heartbeat.sequence == expected else {
            throw TaskPortGuardChannelError.outOfSequence(expected: expected, received: heartbeat.sequence)
        }
        latest = heartbeat
        receivedAt = now
    }

    /// A new connection starts its sequence again.
    public mutating func connectionEnded() {
        latest = nil
        receivedAt = nil
    }

    /// The latest heartbeat while it is fresh at `now`; nil otherwise.
    public func current(at now: TimeInterval) -> TaskPortGuardHeartbeat? {
        guard let latest, let receivedAt, now - receivedAt <= staleAfter, now >= receivedAt else { return nil }
        return latest
    }
}

public enum TaskPortGuardChannelError: Error, Equatable, CustomStringConvertible {
    case lineTooLong
    case unsupportedVersion(Int)
    case outOfSequence(expected: UInt64, received: UInt64)
    case peerRefused
    case socket(String, Int32)

    public var description: String {
        switch self {
        case .lineTooLong: return "heartbeat line too long"
        case .unsupportedVersion(let version): return "heartbeat format \(version) is not supported"
        case .outOfSequence(let expected, let received): return "heartbeat \(received) where \(expected) was due"
        case .peerRefused: return "the socket's peer is not the signed guard running as root"
        case .socket(let operation, let code): return "\(operation) failed (errno \(code))"
        }
    }
}
