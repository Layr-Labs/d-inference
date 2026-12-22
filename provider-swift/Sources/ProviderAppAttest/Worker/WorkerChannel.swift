import Darwin
import Foundation

// The worker's IPC: one Mach message per frame. A socket's peer token names
// the process that created or connected it, whoever writes to it later. Every
// message received here instead carries the kernel's audit trailer, which
// names the task that sent that message, `pidversion` included, so a frame is
// attributed to its actual sender.

/// One received frame body and the audit token of the task that sent it.
struct WorkerDelivery {
    let body: Data
    let sender: WorkerAuditIdentity
    /// The send right the sender attached for answers, which only `hello` and
    /// `bind` carry. The receiver owns it.
    let attached: WorkerSendRight?
}

/// The authenticated pair of one worker connection. Frames go to `peer`, and
/// `receive` accepts a frame only if the kernel names `sender`, the exact task
/// the handshake authenticated, as the task that sent it.
struct WorkerLink: Sendable {
    let inbox: WorkerPort
    let peer: WorkerSendRight
    let sender: WorkerAuditIdentity

    /// Refused once `shutdown` has run, so a link that gave up sends nothing.
    func send(_ frame: WorkerFrame, attaching right: WorkerSendRight? = nil, deadline: WorkerDeadline) throws {
        guard inbox.isOpen else { throw AppAttestWorkerError.connectionClosed }
        try peer.send(WorkerFraming.body(frame), attaching: right, deadline: deadline)
    }

    func receive(deadline: WorkerDeadline) throws -> WorkerFrame {
        let delivery = try inbox.receive(deadline: deadline, peer: peer)
        guard delivery.attached == nil, delivery.sender == sender else { throw AppAttestWorkerError.unauthenticatedPeer }
        return try WorkerFraming.decode(WorkerFrame.self, from: delivery.body)
    }

    /// Ends both directions: the peer's right to `inbox` dies, a waiting
    /// `receive` returns, and `send` is refused.
    func shutdown() { inbox.shutdown() }
}

/// A send right of this task, released when the last reference goes, so no
/// send in progress can use a reused name.
final class WorkerSendRight: @unchecked Sendable {
    let name: mach_port_t

    init(adopting name: mach_port_t) { self.name = name }
    deinit { mach_port_deallocate(mach_task_self_, name) }

    /// Whether the receive right behind this right is gone: its task exited or
    /// shut the port down.
    var isDead: Bool {
        var type: mach_port_type_t = 0
        guard mach_port_type(mach_task_self_, name, &type) == KERN_SUCCESS else { return true }
        return type & WorkerMach.deadNameType != 0
    }

    /// Sends `body` as one message. `right`, when given, goes with it for the
    /// receiver to answer on.
    func send(_ body: Data, attaching right: WorkerSendRight? = nil, deadline: WorkerDeadline) throws {
        guard !body.isEmpty, body.count <= WorkerFraming.maximumBytes else { throw AppAttestWorkerError.frameTooLarge }
        let size = WorkerMach.messageSize(body.count)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let header = buffer.assumingMemoryBound(to: mach_msg_header_t.self)
        let local = right == nil ? 0 : mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND) << 8
        header.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND) | local
        header.pointee.msgh_size = mach_msg_size_t(size)
        header.pointee.msgh_remote_port = name
        header.pointee.msgh_local_port = right?.name ?? mach_port_t(MACH_PORT_NULL)
        header.pointee.msgh_id = WorkerMach.messageID
        buffer.storeBytes(of: UInt32(body.count), toByteOffset: WorkerMach.headerSize, as: UInt32.self)
        body.withUnsafeBytes { source in
            (buffer + WorkerMach.headerSize + 4).copyMemory(from: source.baseAddress!, byteCount: body.count)
        }
        let result = withExtendedLifetime(right) {
            mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(size), 0,
                     mach_port_t(MACH_PORT_NULL), WorkerMach.milliseconds(deadline), mach_port_t(MACH_PORT_NULL))
        }
        switch result {
        case KERN_SUCCESS: return
        case MACH_SEND_TIMED_OUT: throw AppAttestWorkerError.deadlineExceeded
        case MACH_SEND_INVALID_DEST, MACH_SEND_INVALID_REPLY: throw AppAttestWorkerError.connectionClosed
        default: throw AppAttestWorkerError.systemFailure
        }
    }
}

/// A receive right of this task. Every message it delivers carries the audit
/// trailer. The port holds a send right of its own, so its name stays this
/// port's until deinit, a dead name after `shutdown`: a receive never runs on a
/// reused name. Receives therefore take no lock, and `shutdown`, which destroys
/// the receive right, wakes a waiting reader at once and kills the peer's right.
final class WorkerPort: @unchecked Sendable {
    private let name: mach_port_t
    private let lock = NSLock()
    private var destroyed = false

    init() throws {
        var name = mach_port_t(MACH_PORT_NULL)
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &name) == KERN_SUCCESS else {
            throw AppAttestWorkerError.systemFailure
        }
        guard mach_port_insert_right(mach_task_self_, name, name, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, name, MACH_PORT_RIGHT_RECEIVE, -1)
            throw AppAttestWorkerError.systemFailure
        }
        self.name = name
    }

    deinit {
        shutdown()
        mach_port_deallocate(mach_task_self_, name)
    }

    var isOpen: Bool { lock.withLock { !destroyed } }

    /// A send right to this port: for the spawned child, or to attach to a
    /// frame for the peer to answer on.
    func makeSendRight() throws -> WorkerSendRight {
        try lock.withLock {
            guard !destroyed else { throw AppAttestWorkerError.connectionClosed }
            guard mach_port_insert_right(mach_task_self_, name, name, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
                throw AppAttestWorkerError.systemFailure
            }
            return WorkerSendRight(adopting: name)
        }
    }

    func shutdown() {
        lock.withLock {
            guard !destroyed else { return }
            destroyed = true
            mach_port_mod_refs(mach_task_self_, name, MACH_PORT_RIGHT_RECEIVE, -1)
        }
    }

    /// Receives the next frame within `deadline`, in slices of at most 200 ms
    /// so that a dead `peer` ends the wait. A queued frame is delivered before
    /// a dead peer is reported; after `shutdown` every receive fails. A message
    /// that is complex, malformed or over `WorkerFraming.maximumBytes`, or
    /// carries a right other than one send right, is destroyed with its rights
    /// and refused.
    func receive(deadline: WorkerDeadline, peer: WorkerSendRight? = nil) throws -> WorkerDelivery {
        let capacity = WorkerMach.messageSize(WorkerFraming.maximumBytes) + WorkerMach.trailerSize
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        defer { buffer.deallocate() }
        let header = buffer.assumingMemoryBound(to: mach_msg_header_t.self)
        while true {
            guard isOpen else { throw AppAttestWorkerError.connectionClosed }
            header.pointee.msgh_size = mach_msg_size_t(capacity)
            header.pointee.msgh_local_port = name
            // A shutdown during the wait ends it (the right dies); one before
            // it leaves a dead name, which the receive refuses.
            let result = mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT | WorkerMach.auditTrailer, 0,
                                  mach_msg_size_t(capacity), name, min(200, WorkerMach.milliseconds(deadline)),
                                  mach_port_t(MACH_PORT_NULL))
            switch result {
            case KERN_SUCCESS:
                return try Self.delivery(buffer, capacity: capacity)
            case MACH_RCV_TIMED_OUT, MACH_RCV_INTERRUPTED:
                if peer?.isDead == true { throw AppAttestWorkerError.connectionClosed }
                try deadline.check()
            case MACH_RCV_TOO_LARGE:
                throw AppAttestWorkerError.frameTooLarge
            default:
                throw AppAttestWorkerError.connectionClosed
            }
        }
    }

    private static func delivery(_ buffer: UnsafeMutableRawPointer, capacity: Int) throws -> WorkerDelivery {
        let header = buffer.assumingMemoryBound(to: mach_msg_header_t.self)
        let size = Int(header.pointee.msgh_size)
        let bits = header.pointee.msgh_bits
        let reply = bits & WorkerMach.remoteBits
        func refuse(_ error: AppAttestWorkerError) -> AppAttestWorkerError {
            mach_msg_destroy(header)
            return error
        }
        guard bits & MACH_MSGH_BITS_COMPLEX == 0, header.pointee.msgh_id == WorkerMach.messageID,
              reply == 0 || reply == MACH_MSG_TYPE_PORT_SEND,
              size >= WorkerMach.headerSize + 4, size + WorkerMach.trailerSize <= capacity else {
            throw refuse(.invalidMessage)
        }
        let trailer = (buffer + size).loadUnaligned(as: mach_msg_audit_trailer_t.self)
        guard trailer.msgh_trailer_type == MACH_MSG_TRAILER_FORMAT_0,
              Int(trailer.msgh_trailer_size) >= WorkerMach.trailerSize else { throw refuse(.unauthenticatedPeer) }
        let count = Int(buffer.loadUnaligned(fromByteOffset: WorkerMach.headerSize, as: UInt32.self))
        guard count <= WorkerFraming.maximumBytes else { throw refuse(.frameTooLarge) }
        guard count > 0, WorkerMach.messageSize(count) == size else { throw refuse(.invalidMessage) }
        let body = Data(bytes: buffer + WorkerMach.headerSize + 4, count: count)
        let attached = reply == 0 ? nil : WorkerSendRight(adopting: header.pointee.msgh_remote_port)
        return WorkerDelivery(body: body, sender: WorkerAuditIdentity(trailer.msgh_audit), attached: attached)
    }
}

enum WorkerMach {
    static let headerSize = MemoryLayout<mach_msg_header_t>.size
    static let trailerSize = MemoryLayout<mach_msg_audit_trailer_t>.size
    /// "DBAW" on every frame of this channel, so a stray message is refused.
    static let messageID: mach_msg_id_t = 0x4442_4157
    /// On receipt, the right the sender attached.
    static let remoteBits = mach_msg_bits_t(MACH_MSGH_BITS_REMOTE_MASK)
    /// MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
    /// MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT); Swift does not import
    /// the macros.
    static let auditTrailer = (MACH_MSG_TRAILER_FORMAT_0 & 0xf) << 28 | (MACH_RCV_TRAILER_AUDIT & 0xf) << 24
    /// MACH_PORT_TYPE(MACH_PORT_RIGHT_DEAD_NAME).
    static let deadNameType = mach_port_type_t(1) << (MACH_PORT_RIGHT_DEAD_NAME + 16)

    /// Header, a 4-byte body length, then the body padded to 4 bytes.
    static func messageSize(_ bodyCount: Int) -> Int { headerSize + 4 + (bodyCount + 3) & ~3 }

    static func milliseconds(_ deadline: WorkerDeadline) -> mach_msg_timeout_t {
        mach_msg_timeout_t(max(1, min(Double(UInt32.max), ceil(deadline.remaining * 1000))))
    }
}
