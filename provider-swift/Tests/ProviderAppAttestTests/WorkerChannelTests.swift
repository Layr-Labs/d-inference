import Darwin
import Foundation
import XCTest
@testable import ProviderAppAttest

/// Real Mach messages within this process. `WorkerProcessTests` covers the
/// spawned child and its parent.
final class WorkerChannelTests: XCTestCase {
    private let frame = WorkerFrame(generation: UUID(), sequence: 0, body: .authenticated)

    func testEveryFrameNamesTheTaskThatSentIt() throws {
        let inbox = try WorkerPort(), answers = try WorkerPort()
        try inbox.makeSendRight().send(Data("one".utf8), attaching: answers.makeSendRight(), deadline: WorkerDeadline(seconds: 1))
        let delivery = try inbox.receive(deadline: WorkerDeadline(seconds: 1))
        XCTAssertEqual(delivery.body, Data("one".utf8))
        XCTAssertEqual(delivery.sender, try WorkerAuditIdentity.current(), "the kernel names this task, pidversion included")
        let reply = try XCTUnwrap(delivery.attached)
        try reply.send(Data("two".utf8), deadline: WorkerDeadline(seconds: 1))
        XCTAssertEqual(try answers.receive(deadline: WorkerDeadline(seconds: 1)).body, Data("two".utf8))
    }

    /// A link accepts a frame only from the exact task the handshake bound:
    /// the same PID with another `pidversion` (another image after `exec`) is
    /// someone else.
    func testLinkRefusesAFrameFromAnyTaskButItsBoundSender() throws {
        let own = try WorkerAuditIdentity.current()
        var token = audit_token_t()
        withUnsafeMutableBytes(of: &token) { $0.copyBytes(from: own.bytes) }
        token.val.7 &+= 1
        let otherImage = WorkerAuditIdentity(token)
        XCTAssertEqual(otherImage.pid, own.pid)
        XCTAssertNotEqual(otherImage, own)

        let peer = try WorkerPort()
        let bound = try WorkerPort()
        let toBound = try bound.makeSendRight()
        let link = WorkerLink(inbox: bound, peer: try peer.makeSendRight(), sender: otherImage)
        try toBound.send(WorkerFraming.body(frame), deadline: WorkerDeadline(seconds: 1))
        XCTAssertThrowsError(try link.receive(deadline: WorkerDeadline(seconds: 1))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .unauthenticatedPeer)
        }

        let ownLink = WorkerLink(inbox: bound, peer: try peer.makeSendRight(), sender: own)
        try toBound.send(WorkerFraming.body(frame), deadline: WorkerDeadline(seconds: 1))
        XCTAssertEqual(try ownLink.receive(deadline: WorkerDeadline(seconds: 1)).generation, frame.generation)
        // After the handshake no frame may carry a right.
        try toBound.send(WorkerFraming.body(frame), attaching: peer.makeSendRight(), deadline: WorkerDeadline(seconds: 1))
        XCTAssertThrowsError(try ownLink.receive(deadline: WorkerDeadline(seconds: 1))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .unauthenticatedPeer)
        }
    }

    func testSizeBoundsAreExactAndAnOversizedMessageIsDestroyed() throws {
        let inbox = try WorkerPort()
        let right = try inbox.makeSendRight()
        let maximum = WorkerFraming.maximumBytes
        try right.send(Data(repeating: 7, count: maximum), deadline: WorkerDeadline(seconds: 1))
        XCTAssertEqual(try inbox.receive(deadline: WorkerDeadline(seconds: 1)).body.count, maximum)
        for body in [Data(), Data(repeating: 7, count: maximum + 1)] {
            XCTAssertThrowsError(try right.send(body, deadline: WorkerDeadline(seconds: 1))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .frameTooLarge)
            }
        }
        // Larger than a frame may be, by its size or by its declared length.
        try Self.sendRaw(to: right, id: WorkerMach.messageID, extraBits: 0, reply: nil,
                         declaredCount: UInt32(maximum + 4), payload: maximum + 4)
        try Self.sendRaw(to: right, id: WorkerMach.messageID, extraBits: 0, reply: nil, declaredCount: UInt32(maximum + 1))
        for _ in 0..<2 {
            XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 1))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .frameTooLarge)
            }
        }
        XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 0.05)), "nothing refused stays queued") {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
    }

    /// Messages this channel never sends are refused, and the rights they
    /// carry are destroyed with them.
    func testForeignMessagesAreRefusedWithTheirRights() throws {
        let inbox = try WorkerPort()
        let right = try inbox.makeSendRight()
        let carried = try WorkerPort()
        let foreign: [(id: mach_msg_id_t, bits: mach_msg_bits_t, reply: WorkerPort?)] = [
            (0x1234, 0, nil),
            (WorkerMach.messageID, MACH_MSGH_BITS_COMPLEX, nil),
            (WorkerMach.messageID, mach_msg_bits_t(MACH_MSG_TYPE_MAKE_SEND_ONCE) << 8, carried),
        ]
        for message in foreign {
            try Self.sendRaw(to: right, id: message.id, extraBits: message.bits, reply: message.reply)
            XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 1))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .invalidMessage)
            }
        }
        try Self.sendRaw(to: right, id: WorkerMach.messageID, extraBits: 0, reply: nil, declaredCount: 9)
        XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 1)), "a declared length must match the message") {
            XCTAssertEqual($0 as? AppAttestWorkerError, .invalidMessage)
        }
        XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 0.05)), "nothing refused stays queued") {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
        // The refused send-once right was destroyed, which notifies its port.
        XCTAssertThrowsError(try carried.receive(deadline: WorkerDeadline(seconds: 1))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .invalidMessage)
        }
    }

    /// `shutdown` takes no turn behind a reader: each waiting reader returns
    /// at once, and the peer's right dies.
    func testShutdownWakesTheReaderAndKillsThePeersRight() throws {
        for _ in 0..<5 {
            let inbox = try WorkerPort()
            let right = try inbox.makeSendRight()
            let started = ContinuousClock.now
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { inbox.shutdown() }
            XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 5))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .connectionClosed)
            }
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
            XCTAssertTrue(right.isDead)
            XCTAssertThrowsError(try right.send(Data("late".utf8), deadline: WorkerDeadline(seconds: 1))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .connectionClosed)
            }
            XCTAssertThrowsError(try inbox.makeSendRight())
            XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 1))) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .connectionClosed)
            }
            inbox.shutdown()
        }
    }

    /// A link that shut down sends nothing more, so a side that gave up
    /// cannot go on answering its peer.
    func testAShutDownLinkSendsNothing() throws {
        let inbox = try WorkerPort(), peer = try WorkerPort()
        let link = WorkerLink(inbox: inbox, peer: try peer.makeSendRight(), sender: try WorkerAuditIdentity.current())
        link.shutdown()
        XCTAssertThrowsError(try link.send(frame, deadline: WorkerDeadline(seconds: 1))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .connectionClosed)
        }
        XCTAssertThrowsError(try peer.receive(deadline: WorkerDeadline(seconds: 0.05))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
    }

    func testDeadPeerEndsTheWaitOnlyAfterItsQueuedFrames() throws {
        let inbox = try WorkerPort(), peer = try WorkerPort()
        let toPeer = try peer.makeSendRight()
        try inbox.makeSendRight().send(Data("queued".utf8), deadline: WorkerDeadline(seconds: 1))
        peer.shutdown()
        XCTAssertEqual(try inbox.receive(deadline: WorkerDeadline(seconds: 1), peer: toPeer).body, Data("queued".utf8))
        XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 5), peer: toPeer)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .connectionClosed)
        }
    }

    func testIdleReceiveEndsAtItsAbsoluteDeadline() throws {
        let inbox = try WorkerPort()
        let deadline = WorkerDeadline(seconds: 0.03)
        let started = ContinuousClock.now
        XCTAssertThrowsError(try inbox.receive(deadline: deadline)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
        XCTAssertLessThan((ContinuousClock.now - started).components.seconds, 1)
        XCTAssertEqual(deadline.remaining, 0)
    }

    /// Qualification events and replies can be sent from different threads;
    /// each arrives as one whole frame.
    func testConcurrentSendersDeliverWholeFrames() throws {
        struct Payload: Codable { let id: Int; let text: String }
        let inbox = try WorkerPort()
        let right = try inbox.makeSendRight()
        let finished = DispatchGroup()
        let text = String(repeating: "x", count: 24 * 1024)
        for writer in 0..<2 {
            finished.enter()
            DispatchQueue.global().async {
                defer { finished.leave() }
                do {
                    for index in 0..<8 {
                        try right.send(WorkerFraming.body(Payload(id: writer * 8 + index, text: text)), deadline: WorkerDeadline(seconds: 5))
                    }
                } catch { XCTFail("frame send failed: \(error)") }
            }
        }
        var identifiers = Set<Int>()
        for _ in 0..<16 {
            let payload = try WorkerFraming.decode(Payload.self, from: inbox.receive(deadline: WorkerDeadline(seconds: 5)).body)
            XCTAssertEqual(payload.text, text)
            identifiers.insert(payload.id)
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 6), .success)
        XCTAssertEqual(identifiers, Set(0..<16))
    }

    /// A message built by hand, as no `WorkerSendRight.send` would build it.
    private static func sendRaw(to right: WorkerSendRight, id: mach_msg_id_t, extraBits: mach_msg_bits_t,
                                reply: WorkerPort?, declaredCount: UInt32 = 4, payload: Int = 4) throws {
        let complex = extraBits & MACH_MSGH_BITS_COMPLEX != 0
        let offset = WorkerMach.headerSize + (complex ? 4 : 0)
        let size = offset + 4 + payload
        // In this task a port's send right has its receive right's name, which
        // MAKE_SEND_ONCE needs.
        let replyName = try reply?.makeSendRight()
        var buffer = [UInt8](repeating: 0, count: size)
        let result = buffer.withUnsafeMutableBytes { raw in
            let header = raw.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
            header.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND) | extraBits
            header.pointee.msgh_size = mach_msg_size_t(size)
            header.pointee.msgh_remote_port = right.name
            header.pointee.msgh_local_port = replyName?.name ?? mach_port_t(MACH_PORT_NULL)
            header.pointee.msgh_id = id
            raw.storeBytes(of: declaredCount, toByteOffset: offset, as: UInt32.self)
            return withExtendedLifetime(replyName) {
                mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(size), 0,
                         mach_port_t(MACH_PORT_NULL), 1000, mach_port_t(MACH_PORT_NULL))
            }
        }
        guard result == KERN_SUCCESS else { throw AppAttestWorkerError.systemFailure }
    }
}

extension WorkerAuditIdentity {
    /// This task's own audit token, as the kernel reports it.
    static func current() throws -> Self {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS,
              Int(count) * MemoryLayout<integer_t>.size == MemoryLayout<audit_token_t>.size else {
            throw AppAttestWorkerError.unauthenticatedPeer
        }
        return Self(token)
    }
}
