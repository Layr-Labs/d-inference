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
                note(failure: "the guard closed the connection")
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
        let descriptor = try TaskPortGuardSocket.connect(to: socketPath)
        defer { close(descriptor) }
        guard verifyPeer(descriptor) else { throw TaskPortGuardChannelError.peerRefused }
        // Short reads, so a stop is seen within a second.
        TaskPortGuardSocket.setTimeouts(descriptor, seconds: 1)
        var buffer = TaskPortGuardLineBuffer()
        var bytes = [UInt8](repeating: 0, count: TaskPortGuardHeartbeatCoding.maximumLineBytes)
        while !isStopped {
            let count = read(descriptor, &bytes, bytes.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw TaskPortGuardChannelError.socket("read", errno)
            }
            for line in try buffer.append(Data(bytes[0..<count])) {
                let heartbeat = try TaskPortGuardHeartbeatCoding.decodeLine(line)
                let now = clock()
                try lock.withLock {
                    try record.accept(heartbeat, at: now)
                    failure = nil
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
            let descriptor = try TaskPortGuardSocket.connect(to: socketPath)
            defer { close(descriptor) }
            guard verifyPeer(descriptor) else { throw TaskPortGuardChannelError.peerRefused }
            TaskPortGuardSocket.setTimeouts(descriptor, seconds: timeout)
            var buffer = TaskPortGuardLineBuffer()
            var bytes = [UInt8](repeating: 0, count: TaskPortGuardHeartbeatCoding.maximumLineBytes)
            while true {
                let count = read(descriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return (nil, "no heartbeat within \(Int(timeout)) s") }
                if let line = try buffer.append(Data(bytes[0..<count])).first {
                    let heartbeat = try TaskPortGuardHeartbeatCoding.decodeLine(line)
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
}
