import Darwin
import Foundation
import Security
import XCTest
@testable import ProviderAppAttest

/// These are real child, Mach channel, kill and reap tests, not Apple
/// qualification. The unsigned test peer deliberately cannot pass production
/// code authentication.
final class WorkerProcessTests: XCTestCase {
    /// The peer takes its parent's port as the worker does (`WorkerSpawnHandoff`)
    /// and builds channel messages by hand (`WorkerMach`: header, 4-byte body
    /// length, body padded to 4 bytes).
    private let peerProgram = #"""
import base64, ctypes, json, os, signal, struct, sys, time
system = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
task = ctypes.c_uint.in_dll(system, 'mach_task_self_').value

def handoff():
    ports, count = ctypes.POINTER(ctypes.c_uint)(), ctypes.c_uint(0)
    if system.mach_ports_lookup(task, ctypes.byref(ports), ctypes.byref(count)) != 0 or count.value < 3 or ports[2] == 0:
        sys.exit(3)
    return ports[2]

def send(destination, body, reply=0):
    padded = (len(body) + 3) & ~3
    size = 28 + padded
    bits = 19 | (20 << 8 if reply else 0)  # COPY_SEND; MAKE_SEND for the reply right
    message = struct.pack('<IIIIIiI', bits, size, destination, reply, 0, 0x44424157, len(body)) + body.ljust(padded, b'\0')
    if system.mach_msg(ctypes.create_string_buffer(message, size), 1, size, 0, 0, 0, 0) != 0:
        sys.exit(4)

def sender_of_next(port):
    buffer = ctypes.create_string_buffer(4096)
    if system.mach_msg(buffer, 2 | (3 << 24), 0, 4096, port, 0, 0) != 0:  # MACH_RCV_MSG with the audit trailer
        sys.exit(5)
    size = struct.unpack_from('<I', buffer.raw, 4)[0]
    return buffer.raw[size + 20:size + 52]  # mach_msg_audit_trailer_t.msgh_audit

parent = handoff()
mode = sys.argv[1]
if mode == "reply":
    size = struct.unpack('!I', os.read(3, 4))[0]
    body = b''
    while len(body) < size:
        body += os.read(3, size - len(body))
    send(parent, body)
elif mode == "parent":
    port = ctypes.c_uint(0)
    system.mach_port_allocate(task, 1, ctypes.byref(port))
    send(parent, b'"hello"', port.value)
    send(parent, json.dumps(base64.b64encode(sender_of_next(port.value)).decode()).encode())
elif mode == "stopped":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    os.kill(os.getpid(), signal.SIGSTOP)
# In never_callback mode there is no reply, ever. A supervisor must end this
# process; a late completion is not available to rescue the test.
time.sleep(120)
"""#

    private func launch(_ mode: String, slot: WorkerProcessSlot, frame: WorkerFrame? = nil, inbox: WorkerPort? = nil,
                        verify: (pid_t) throws -> Void = { _ in }) throws -> (WorkerProcess, WorkerPort) {
        let inbox = try inbox ?? WorkerPort()
        let child = try slot.launch(executable: try python(), arguments: ["-c", peerProgram, mode],
                                    bootstrap: WorkerFraming.encode(frame ?? WorkerFrame(generation: UUID(), sequence: 0, body: .authenticated)),
                                    inbox: inbox, epoch: slot.currentEpoch(), verifyLaunched: verify)
        return (child, inbox)
    }

    private func python() throws -> URL {
        let python = URL(fileURLWithPath: "/usr/bin/python3")
        guard FileManager.default.isExecutableFile(atPath: python.path) else { throw XCTSkip("system Python test peer unavailable") }
        return python
    }

    private func launchRefused(_ mode: String, slot: WorkerProcessSlot, inbox: WorkerPort,
                               verify: (pid_t) throws -> Void) throws -> (pid: pid_t, error: AppAttestWorkerError?) {
        var checked: pid_t = 0
        var refusal: AppAttestWorkerError?
        XCTAssertThrowsError(try slot.launch(
            executable: python(), arguments: ["-c", peerProgram, mode],
            bootstrap: WorkerFraming.encode(WorkerFrame(generation: UUID(), sequence: 0, body: .authenticated)),
            inbox: inbox, epoch: slot.currentEpoch(), verifyLaunched: { checked = $0; try verify($0) })) { refusal = $0 as? AppAttestWorkerError }
        XCTAssertNotEqual(checked, 0, "the check ran on the spawned child")
        return (checked, refusal)
    }

    private func frame(from inbox: WorkerPort, seconds: Double) throws -> WorkerFrame {
        try WorkerFraming.decode(WorkerFrame.self, from: inbox.receive(deadline: WorkerDeadline(seconds: seconds)).body)
    }

    private func sleeper(_ slot: WorkerProcessSlot, epoch: UInt64) throws -> WorkerProcess {
        try slot.launch(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"], bootstrap: Data(),
                        inbox: WorkerPort(), epoch: epoch, verifyLaunched: { _ in })
    }

    func testNeverReturningChildIsReapedBeforeReplacementCanReply() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let (stalled, inbox) = try launch("never_callback", slot: slot)
        XCTAssertThrowsError(try frame(from: inbox, seconds: 0.03)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .deadlineExceeded)
        }
        // A second process cannot bypass an outstanding owner, even before kill.
        XCTAssertThrowsError(try sleeper(slot, epoch: slot.currentEpoch()))
        try slot.cancel()
        XCTAssertThrowsError(try stalled.requireAlive())
        var status: Int32 = 0
        XCTAssertEqual(waitpid(stalled.pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD, "the supervisor must reap, not merely signal")
        let expected = WorkerFrame(generation: UUID(), sequence: 1, body: .authenticated)
        let (replacement, replacementInbox) = try launch("reply", slot: slot, frame: expected)
        try replacement.requireAlive()
        let actual = try frame(from: replacementInbox, seconds: 10)
        XCTAssertEqual(actual.generation, expected.generation)
        XCTAssertEqual(actual.sequence, expected.sequence)
    }

    func testStoppedChildEscalatesToKillAndStaleCancellationCannotKillSuccessor() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let oldEpoch = try slot.currentEpoch()
        let (stalled, inbox) = try launch("stopped", slot: slot)
        let stopDeadline = WorkerDeadline(seconds: 5)
        var status: Int32 = 0
        while true {
            let result = waitpid(stalled.pid, &status, WUNTRACED | WNOHANG)
            if result == stalled.pid {
                XCTAssertEqual(status & 0xff, 0x7f, "the child must actually be stopped before cancellation")
                break
            }
            try stopDeadline.check()
            usleep(1_000)
        }
        XCTAssertThrowsError(try frame(from: inbox, seconds: 0.03))
        let started = ContinuousClock.now
        try slot.cancel(expectedEpoch: oldEpoch)
        let elapsed = (ContinuousClock.now - started).components
        XCTAssertGreaterThanOrEqual(elapsed.seconds, 2, "SIGTERM is ignored, so the grace period must elapse")
        XCTAssertLessThan(elapsed.seconds, 5)
        XCTAssertThrowsError(try stalled.requireAlive())
        XCTAssertEqual(waitpid(stalled.pid, &status, WNOHANG), -1)
        XCTAssertEqual(errno, ECHILD)
        let (replacement, _) = try launch("never_callback", slot: slot)
        try slot.cancel(expectedEpoch: oldEpoch)
        XCTAssertNoThrow(try replacement.requireAlive())
    }

    func testPermanentStopRejectsRespawn() throws {
        let slot = WorkerProcessSlot()
        let epoch = try slot.currentEpoch()
        try slot.cancel(permanently: true)
        XCTAssertThrowsError(try slot.currentEpoch())
        XCTAssertThrowsError(try sleeper(slot, epoch: epoch))
    }

    func testQualificationSuspendsOnlyCurrentOwnedWorkerOnce() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let epoch = try slot.currentEpoch()
        let (child, _) = try launch("never_callback", slot: slot)
        try slot.suspendOwnedWorkerForQualification(expectedEpoch: epoch, expectedProcess: child)
        XCTAssertEqual(try processStatus(child), UInt32(SSTOP))
        XCTAssertNoThrow(try child.requireAlive(), "a stopped child is still owned, not reaped")
        XCTAssertThrowsError(try slot.suspendOwnedWorkerForQualification(expectedEpoch: epoch, expectedProcess: child)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .busy)
        }
        try slot.cancel(permanently: true)
        XCTAssertThrowsError(try child.requireAlive())
        XCTAssertNoThrow(try slot.cancel(permanently: true), "repeated stop must remain safe")
    }

    func testCancelledQualificationCannotSuspendReplacementOrReapedProcess() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let oldEpoch = try slot.currentEpoch()
        let (old, _) = try launch("never_callback", slot: slot)
        try slot.cancel(expectedEpoch: oldEpoch)
        let (replacement, _) = try launch("never_callback", slot: slot)
        let newEpoch = try slot.currentEpoch()
        for (epoch, process) in [(oldEpoch, old), (oldEpoch, replacement), (newEpoch, old)] {
            XCTAssertThrowsError(try slot.suspendOwnedWorkerForQualification(expectedEpoch: epoch, expectedProcess: process)) {
                XCTAssertEqual($0 as? AppAttestWorkerError, .staleExchange)
            }
        }
        XCTAssertThrowsError(try old.suspendOwnedWorkerForQualification()) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .connectionClosed)
        }
        XCTAssertNotEqual(try processStatus(replacement), UInt32(SSTOP))
        XCTAssertNoThrow(try replacement.requireAlive())
    }

    func testConcurrentQualificationAndCancellationSerializeSignalWithReaping() throws {
        for _ in 0..<8 {
            let slot = WorkerProcessSlot()
            defer { try? slot.cancel(permanently: true) }
            let epoch = try slot.currentEpoch()
            let (child, _) = try launch("never_callback", slot: slot)
            let start = DispatchSemaphore(value: 0), ready = DispatchGroup(), finished = DispatchGroup()
            for action in 0..<2 {
                ready.enter(); finished.enter()
                DispatchQueue.global().async {
                    ready.leave()
                    start.wait()
                    defer { finished.leave() }
                    do {
                        if action == 0 {
                            try slot.suspendOwnedWorkerForQualification(expectedEpoch: epoch, expectedProcess: child)
                        } else {
                            try slot.cancel(expectedEpoch: epoch)
                        }
                    } catch {
                        // Cancellation won the ownership lock before the fault.
                        XCTAssertEqual(action, 0)
                        XCTAssertEqual(error as? AppAttestWorkerError, .staleExchange)
                    }
                }
            }
            XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
            start.signal(); start.signal()
            XCTAssertEqual(finished.wait(timeout: .now() + 6), .success)
            XCTAssertThrowsError(try child.requireAlive())
            var status: Int32 = 0
            XCTAssertEqual(waitpid(child.pid, &status, WNOHANG), -1)
            XCTAssertEqual(errno, ECHILD)
            let (replacement, _) = try launch("never_callback", slot: slot)
            XCTAssertThrowsError(try slot.suspendOwnedWorkerForQualification(expectedEpoch: epoch, expectedProcess: child))
            XCTAssertNotEqual(try processStatus(replacement), UInt32(SSTOP))
        }
    }

    func testChildIsCheckedSuspendedAndRunsOnlyOnceAccepted() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        var observed: (status: UInt32, userTime: UInt64, codeValid: Bool)?
        let expected = WorkerFrame(generation: UUID(), sequence: 2, body: .authenticated)
        let (child, inbox) = try launch("reply", slot: slot, frame: expected) { pid in
            // Its code is found by PID while it is suspended, as the production check finds it.
            var code: SecCode?
            let found = SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary,
                                                       [], &code) == errSecSuccess
            observed = (try Self.status(pid), Self.userTime(pid), found && code.map { SecCodeCheckValidity($0, [], nil) } == errSecSuccess)
        }
        XCTAssertEqual(observed?.status, UInt32(SSTOP), "the check runs before the child's first instruction")
        XCTAssertEqual(observed?.userTime, 0)
        XCTAssertEqual(observed?.codeValid, true)
        try child.requireAlive()
        // Accepted, it runs and reads the bootstrap written after the check.
        let echoed = try frame(from: inbox, seconds: 10)
        XCTAssertEqual(echoed.generation, expected.generation)
        XCTAssertEqual(echoed.sequence, expected.sequence)
    }

    func testRefusedChildIsKilledUnrunAndNeverGetsItsBootstrap() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let inbox = try WorkerPort()
        let refused = try launchRefused("reply", slot: slot, inbox: inbox) { _ in
            throw AppAttestWorkerError.executableChanged
        }
        XCTAssertEqual(refused.error, .executableChanged)
        Self.assertReaped(refused.pid)
        XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 0.5)), "it never ran, so it never sent a frame")
        // The slot keeps no refused child: a replacement launches.
        let (replacement, _) = try launch("never_callback", slot: slot)
        XCTAssertNoThrow(try replacement.requireAlive())
    }

    func testChildResumedDuringItsCheckIsRefused() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        // Another process of this user resumes the child while it is checked; the check itself passes.
        let refused = try launchRefused("never_callback", slot: slot, inbox: WorkerPort()) { pid in
            XCTAssertEqual(kill(pid, SIGCONT), 0)
            let deadline = WorkerDeadline(seconds: 5)
            while Self.userTime(pid) == 0, deadline.remaining > 0 { usleep(1_000) }
        }
        XCTAssertEqual(refused.error, .unauthenticatedPeer)
        Self.assertReaped(refused.pid)
    }

    func testProductionCheckRefusesOtherCodeBeforeItRuns() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let expected = WorkerCodeIdentity(cdHash: Data(repeating: 1, count: 20), binaryHash: String(repeating: "a", count: 64),
                                          executable: URL(fileURLWithPath: "/not-used"))
        let inbox = try WorkerPort()
        let refused = try launchRefused("reply", slot: slot, inbox: inbox, verify: expected.authenticateLaunched(pid:))
        XCTAssertEqual(refused.error, .unauthenticatedPeer)
        Self.assertReaped(refused.pid)
        XCTAssertThrowsError(try inbox.receive(deadline: WorkerDeadline(seconds: 0.5)))
    }

    private static func status(_ pid: pid_t) throws -> UInt32 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            throw AppAttestWorkerError.connectionClosed
        }
        return info.pbi_status
    }

    private static func chipName() -> String {
        var name = [CChar](repeating: 0, count: 128), size = 127
        return sysctlbyname("machdep.cpu.brand_string", &name, &size, nil, 0) == 0 ? String(cString: name) : "an unknown chip"
    }

    private static func userTime(_ pid: pid_t) -> UInt64 {
        var usage = rusage_info_v4()
        let read = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return read == 0 ? usage.ri_user_time : 0
    }

    private static func assertReaped(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) {
        var status: Int32 = 0
        XCTAssertEqual(waitpid(pid, &status, WNOHANG), -1, file: file, line: line)
        XCTAssertEqual(errno, ECHILD, "a refused child is reaped, not left suspended or running", file: file, line: line)
    }

    private func processStatus(_ child: WorkerProcess) throws -> UInt32 {
        try Self.status(child.pid)
    }

    func testHiddenEntryRejectsUnauthenticatedLaunchBeforeOrdinaryCLI() throws {
        let bundle = Bundle(for: Self.self).bundleURL
        let executable = bundle.deletingLastPathComponent().appendingPathComponent("darkbloom")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path))
        // On a build machine the first start of this file can take seconds. The app starts its worker from the file
        // it is running itself, so the next start has the app's limit: 10 seconds (`AppAttestWorkerClient`).
        try assertHiddenEntryRejects(executable, start: "first", within: 60)
        try assertHiddenEntryRejects(executable, start: "next", within: 10)
    }

    private func assertHiddenEntryRejects(_ executable: URL, start: String, within seconds: Double) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process(), output = Pipe()
        process.executableURL = executable
        process.arguments = [AppAttestWorkerHost.argument]
        process.environment = ["HOME": home.path, "DARKBLOOM_NO_UPDATE_CHECK": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output; process.standardError = output
        let began = ContinuousClock.now
        try process.run()
        let launched = ContinuousClock.now
        let deadline = WorkerDeadline(seconds: seconds)
        while process.isRunning, deadline.remaining > 0 { usleep(1_000) }
        let watched = ContinuousClock.now, late = process.isRunning
        if late { _ = kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        print("hidden entry, \(start) start on \(Self.chipName()): launch \(launched - began), "
            + "\(late ? "killed" : "ended") after \(watched - launched), reaped after \(ContinuousClock.now - watched)")
        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, 78)
        XCTAssertTrue(output.fileHandleForReading.readDataToEndOfFile().isEmpty,
                      "the hidden mode must not run normal CLI help, notices or diagnostics")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }

    /// The kernel names the sender of each frame: the child for `hello`, this
    /// process for the frame the child receives, whatever a frame claims.
    func testKernelTokenIdentifiesActualChildAndParentNotClaims() throws {
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let (child, inbox) = try launch("parent", slot: slot)
        let hello = try inbox.receive(deadline: WorkerDeadline(seconds: 10))
        let own = try WorkerAuditIdentity.current()
        XCTAssertEqual(hello.sender.pid, child.pid)
        XCTAssertEqual(hello.sender.uid, geteuid())
        XCTAssertNotEqual(hello.sender.bytes, own.bytes)
        let link = WorkerLink(inbox: inbox, peer: try XCTUnwrap(hello.attached), sender: hello.sender)
        try link.send(WorkerFrame(generation: UUID(), sequence: 0, body: .authenticated), deadline: WorkerDeadline(seconds: 5))
        let report = try inbox.receive(deadline: WorkerDeadline(seconds: 10))
        XCTAssertEqual(report.sender, hello.sender, "every later frame names the same task")
        XCTAssertEqual(Data(base64Encoded: try WorkerFraming.decode(String.self, from: report.body)), own.bytes)
        XCTAssertNoThrow(try hello.sender.code())
    }

    /// A process other than the bound peer that holds a send right to the
    /// inbox (here a second child handed one at spawn) is named as itself by
    /// the kernel, so the link refuses its frame.
    func testFrameFromAnotherHolderOfTheRightIsRefused() throws {
        let slot = WorkerProcessSlot(), other = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true); try? other.cancel(permanently: true) }
        let (_, inbox) = try launch("parent", slot: slot)
        let hello = try inbox.receive(deadline: WorkerDeadline(seconds: 10))
        let link = WorkerLink(inbox: inbox, peer: try XCTUnwrap(hello.attached), sender: hello.sender)
        let (sender, _) = try launch("reply", slot: other, inbox: inbox)
        XCTAssertThrowsError(try link.receive(deadline: WorkerDeadline(seconds: 10))) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .unauthenticatedPeer)
        }
        XCTAssertNotEqual(sender.pid, hello.sender.pid)
    }

    func testUnsignedSelfAndWrongCodePeerNeverPassProductionRequirement() throws {
        // XCTest (even if development-signed) is not the qualified provider.
        XCTAssertThrowsError(try WorkerCodeIdentity.current()) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .unauthenticatedPeer)
        }
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let (child, inbox) = try launch("parent", slot: slot)
        let peer = try inbox.receive(deadline: WorkerDeadline(seconds: 10)).sender
        let expected = WorkerCodeIdentity(cdHash: Data(repeating: 1, count: 20), binaryHash: String(repeating: "a", count: 64), executable: URL(fileURLWithPath: "/not-used"))
        XCTAssertThrowsError(try expected.authenticate(peer, expectedPID: child.pid)) {
            XCTAssertEqual($0 as? AppAttestWorkerError, .unauthenticatedPeer)
        }
        XCTAssertThrowsError(try expected.authenticate(peer, expectedPID: getpid()))
        XCTAssertThrowsError(try expected.authenticate(WorkerAuditIdentity.current(), expectedPID: getpid()))
    }

    /// Only the worker's own spawn sees the handoff, in its slot, and the
    /// registration this process had before is restored.
    /// Cancelling while a reader waits on the worker's inbox ends that wait
    /// with a closed connection at once; the cancel waits only for the worker
    /// to stop, not for the reader's deadline.
    func testCancelEndsAReaderBlockedOnTheInbox() throws {
        final class Outcome: @unchecked Sendable { var error: AppAttestWorkerError? }
        let slot = WorkerProcessSlot()
        defer { try? slot.cancel(permanently: true) }
        let (_, inbox) = try launch("never_callback", slot: slot)
        let outcome = Outcome()
        let returned = expectation(description: "the blocked reader returns")
        DispatchQueue.global().async {
            do { _ = try inbox.receive(deadline: WorkerDeadline(seconds: 30)) } catch { outcome.error = error as? AppAttestWorkerError }
            returned.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        let started = ContinuousClock.now
        try slot.cancel()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "TERM, its grace, then KILL")
        wait(for: [returned], timeout: 5)
        XCTAssertEqual(outcome.error, .connectionClosed)
    }
}
