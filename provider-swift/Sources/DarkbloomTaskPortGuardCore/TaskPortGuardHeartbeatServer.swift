import Darwin
import Foundation

/// The guard's end of the heartbeat channel. Every accepted connection whose
/// peer passes `verifyPeer` gets a heartbeat at once and then every
/// `interval`, until it closes; any other peer is closed without one.
public final class TaskPortGuardHeartbeatServer: @unchecked Sendable {
    public typealias PeerCheck = @Sendable (Int32) -> Bool

    /// Connections served at once; a provider keeps one, `doctor` opens one briefly.
    public static let maximumConnections = 8

    private let listener: Int32
    private let interval: TimeInterval
    private let verifyPeer: PeerCheck
    private let heartbeat: @Sendable (UInt64) -> TaskPortGuardHeartbeat
    private let lock = NSLock()
    private var stopped = false
    private var connections = 0
    private let wake = DispatchSemaphore(value: 0)

    /// `heartbeat`: the heartbeat to send with this sequence number.
    public init(listener: Int32, interval: TimeInterval = TaskPortGuardHeartbeat.interval,
                verifyPeer: @escaping PeerCheck, heartbeat: @escaping @Sendable (UInt64) -> TaskPortGuardHeartbeat) {
        self.listener = listener
        self.interval = interval
        self.verifyPeer = verifyPeer
        self.heartbeat = heartbeat
    }

    public func start() {
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "task-port-guard.accept"
        thread.start()
    }

    /// Stops accepting and ends every connection at its next heartbeat.
    public func stop() {
        lock.withLock { stopped = true }
        shutdown(listener, SHUT_RDWR)
        close(listener)
        for _ in 0..<Self.maximumConnections { wake.signal() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func acceptLoop() {
        while !isStopped {
            let descriptor = accept(listener, nil, nil)
            if descriptor < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                // Out of descriptors or buffers for a moment: keep listening, or the provider would see no
                // heartbeat until the guard restarted.
                if [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(errno) {
                    usleep(100_000)
                    continue
                }
                // The listener itself is gone (`stop`).
                return
            }
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let admitted = lock.withLock { () -> Bool in
                guard connections < Self.maximumConnections else { return false }
                connections += 1
                return true
            }
            guard admitted else {
                close(descriptor)
                continue
            }
            let thread = Thread { [self] in
                serve(descriptor)
                lock.withLock { connections -= 1 }
            }
            thread.name = "task-port-guard.heartbeat"
            thread.start()
        }
    }

    private func serve(_ descriptor: Int32) {
        defer { close(descriptor) }
        guard verifyPeer(descriptor) else { return }
        // A peer that stops reading can't hold this thread past one interval per write.
        TaskPortGuardSocket.setTimeouts(descriptor, seconds: interval)
        var sequence: UInt64 = 1
        while !isStopped {
            guard let line = try? TaskPortGuardHeartbeatCoding.encodeLine(heartbeat(sequence)),
                  (try? TaskPortGuardSocket.writeAll(descriptor, line)) != nil else { return }
            sequence &+= 1
            _ = wake.wait(timeout: .now() + interval)
        }
    }
}
