import Darwin
import Foundation

/// Seconds on `CLOCK_MONOTONIC`, which on macOS keeps counting while the Mac
/// sleeps, so a heartbeat from before a sleep is stale after it.
public enum TaskPortGuardClock {
    public static func now() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }
}

/// The provider's end of the heartbeat channel: one connection to the guard
/// at a time, opened again after `retryDelay` whenever it fails or ends. Only
/// a connection whose peer passes `verifyPeer` (root, signed as the guard) is
/// read, and only a fresh, in-sequence heartbeat counts.
public final class TaskPortGuardLink: @unchecked Sendable {
    public typealias PeerCheck = @Sendable (Int32) -> Bool

    private let socketPath: String
    private let retryDelay: TimeInterval
    private let verifyPeer: PeerCheck
    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var record: TaskPortGuardHeartbeatRecord
    private var failure: String?
    private var stopped = false
    private var started = false
    private let wake = DispatchSemaphore(value: 0)

    public init(socketPath: String = TaskPortGuardIdentity.socketPath,
                staleAfter: TimeInterval = TaskPortGuardHeartbeatRecord.defaultStaleAfter,
                retryDelay: TimeInterval = 2,
                verifyPeer: @escaping PeerCheck = TaskPortGuardPeer.isGuard,
                clock: @escaping @Sendable () -> TimeInterval = TaskPortGuardClock.now) {
        self.socketPath = socketPath
        self.retryDelay = retryDelay
        self.verifyPeer = verifyPeer
        self.clock = clock
        record = TaskPortGuardHeartbeatRecord(staleAfter: staleAfter)
    }

    public func start() {
        let begin = lock.withLock { () -> Bool in
            defer { started = true }
            return !started && !stopped
        }
        guard begin else { return }
        let thread = Thread { [self] in run() }
        thread.name = "task-port-guard.link"
        thread.start()
    }

    public func stop() {
        lock.withLock { stopped = true }
        wake.signal()
    }

    /// The latest heartbeat while it is fresh; nil when there is none.
    public func heartbeat() -> TaskPortGuardHeartbeat? {
        let now = clock()
        return lock.withLock { record.current(at: now) }
    }

    /// Why the last connection attempt or connection ended, while no fresh
    /// heartbeat is held.
    public func lastFailure() -> String? {
        lock.withLock { failure }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func run() {
        while !isStopped {
            do {
                try readOneConnection()
                note(failure: Self.closedByGuard)
            } catch {
                note(failure: "\(error)")
            }
            _ = wake.wait(timeout: .now() + retryDelay)
        }
    }

    private func note(failure reason: String) {
        lock.withLock {
            record.connectionEnded()
            failure = reason
        }
    }

    private func readOneConnection() throws {
        // Short reads, so a stop is seen within a second.
        var connection = try GuardConnection(socketPath: socketPath, verifyPeer: verifyPeer, readTimeout: 1)
        defer { connection.close() }
        while !isStopped {
            switch try connection.read() {
            case .closed:
                return
            case .timedOut:
                continue
            case .heartbeats(let heartbeats):
                for heartbeat in heartbeats {
                    let now = clock()
                    try lock.withLock {
                        try record.accept(heartbeat, at: now)
                        failure = nil
                    }
                }
            }
        }
    }

    /// One heartbeat from a fresh connection, within `timeout`: what `doctor`
    /// reads without a running link. Nil, with the reason, when there is none.
    public static func probe(socketPath: String = TaskPortGuardIdentity.socketPath, timeout: TimeInterval = 2,
                             verifyPeer: PeerCheck = TaskPortGuardPeer.isGuard)
        -> (heartbeat: TaskPortGuardHeartbeat?, failure: String?) {
        do {
            var connection = try GuardConnection(socketPath: socketPath, verifyPeer: verifyPeer, readTimeout: timeout)
            defer { connection.close() }
            while true {
                switch try connection.read() {
                case .closed:
                    return (nil, closedByGuard)
                case .timedOut:
                    return (nil, "no heartbeat within \(Int(timeout)) s")
                case .heartbeats(let heartbeats):
                    guard let heartbeat = heartbeats.first else { continue }
                    guard heartbeat.sequence == 1 else {
                        throw TaskPortGuardChannelError.outOfSequence(expected: 1, received: heartbeat.sequence)
                    }
                    return (heartbeat, nil)
                }
            }
        } catch {
            return (nil, "\(error)")
        }
    }

    private static let closedByGuard = "the guard closed the connection"
}

/// A connection to the guard's socket, kept only when its peer passes the
/// check, so nothing is read from any other peer.
private struct GuardConnection {
    enum Read {
        /// The heartbeats this read completed; none when it ended mid-line.
        case heartbeats([TaskPortGuardHeartbeat])
        case timedOut
        case closed
    }

    private let descriptor: Int32
    private var buffer = TaskPortGuardLineBuffer()
    private var bytes = [UInt8](repeating: 0, count: TaskPortGuardHeartbeatCoding.maximumLineBytes)

    /// Each read waits at most `readTimeout`.
    init(socketPath: String, verifyPeer: TaskPortGuardLink.PeerCheck, readTimeout: TimeInterval) throws {
        let descriptor = try TaskPortGuardSocket.connect(to: socketPath)
        guard verifyPeer(descriptor) else {
            Darwin.close(descriptor)
            throw TaskPortGuardChannelError.peerRefused
        }
        TaskPortGuardSocket.setTimeouts(descriptor, seconds: readTimeout)
        self.descriptor = descriptor
    }

    func close() {
        Darwin.close(descriptor)
    }

    mutating func read() throws -> Read {
        while true {
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count == 0 { return .closed }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN { return .timedOut }
                throw TaskPortGuardChannelError.socket("read", errno)
            }
            let lines = try buffer.append(Data(bytes[0..<count]))
            return .heartbeats(try lines.map(TaskPortGuardHeartbeatCoding.decodeLine))
        }
    }
}
