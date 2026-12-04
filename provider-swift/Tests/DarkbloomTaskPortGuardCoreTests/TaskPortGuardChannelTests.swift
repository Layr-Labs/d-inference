import DarkbloomTaskPortGuardCore
import Darwin
import Foundation
import Testing

/// The heartbeat channel over a real UNIX socket in a temporary directory,
/// with the peer check replaced: the test process is neither root nor
/// Darkbloom-signed, which the last tests show the real checks refuse.
@Suite("Task port guard heartbeat channel", .serialized)
struct TaskPortGuardChannelTests {
    final class Directory {
        let path: String
        init() {
            path = NSTemporaryDirectory() + "tpg-\(UUID().uuidString.prefix(8))"
            mkdir(path, 0o755)
        }
        var socket: String { path + "/h.sock" }
        deinit {
            unlink(socket)
            rmdir(path)
        }
    }

    func server(_ directory: Directory, interval: TimeInterval = 0.1, accepts: Bool = true,
                state: EndpointSecurityState = .active) throws -> TaskPortGuardHeartbeatServer {
        let listener = try TaskPortGuardSocket.listen(at: directory.socket)
        let server = TaskPortGuardHeartbeatServer(listener: listener, interval: interval, verifyPeer: { _ in accepts }) {
            TaskPortGuardHeartbeat(sequence: $0, endpointSecurity: state, deniedControl: 7)
        }
        server.start()
        return server
    }

    func waitUntil(_ condition: () -> Bool, within seconds: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    @Test func theLinkHoldsAFreshHeartbeatWhileTheGuardSendsAndLosesItWhenItStops() throws {
        let directory = Directory()
        let server = try server(directory)
        let link = TaskPortGuardLink(socketPath: directory.socket, staleAfter: 0.5, retryDelay: 0.1,
                                     verifyPeer: { _ in true })
        link.start()
        defer { link.stop() }

        #expect(waitUntil { (link.heartbeat()?.sequence ?? 0) >= 3 })
        #expect(link.heartbeat()?.deniedControl == 7)
        #expect(link.lastFailure() == nil)

        server.stop()
        #expect(waitUntil { link.heartbeat() == nil })
        #expect(link.lastFailure() != nil)
    }

    @Test func theLinkReconnectsAndStartsTheSequenceAgain() throws {
        let directory = Directory()
        var server = try server(directory)
        let link = TaskPortGuardLink(socketPath: directory.socket, staleAfter: 0.5, retryDelay: 0.1,
                                     verifyPeer: { _ in true })
        link.start()
        defer { link.stop() }
        #expect(waitUntil { link.heartbeat() != nil })

        server.stop()
        #expect(waitUntil { link.heartbeat() == nil })
        server = try self.server(directory)
        defer { server.stop() }
        #expect(waitUntil { link.heartbeat() != nil })
    }

    @Test func theLinkReadsNothingFromAPeerItDoesNotVerify() throws {
        let directory = Directory()
        let server = try server(directory)
        defer { server.stop() }
        let link = TaskPortGuardLink(socketPath: directory.socket, retryDelay: 0.1, verifyPeer: { _ in false })
        link.start()
        defer { link.stop() }
        #expect(waitUntil { link.lastFailure() == "\(TaskPortGuardChannelError.peerRefused)" })
        #expect(link.heartbeat() == nil)
    }

    @Test func theGuardSendsNothingToAPeerItDoesNotVerify() throws {
        let directory = Directory()
        let server = try server(directory, accepts: false)
        defer { server.stop() }
        let probe = TaskPortGuardLink.probe(socketPath: directory.socket, timeout: 1, verifyPeer: { _ in true })
        #expect(probe.heartbeat == nil)
        // Closed at once, not a timeout.
        #expect(probe.failure == "the guard closed the connection")
    }

    @Test func aProbeReadsTheFirstHeartbeat() throws {
        let directory = Directory()
        let server = try server(directory, state: .notEntitled)
        defer { server.stop() }
        let probe = TaskPortGuardLink.probe(socketPath: directory.socket, timeout: 1, verifyPeer: { _ in true })
        #expect(probe.heartbeat == TaskPortGuardHeartbeat(sequence: 1, endpointSecurity: .notEntitled, deniedControl: 7))
        #expect(probe.failure == nil)

        let nothing = TaskPortGuardLink.probe(socketPath: directory.path + "/none.sock", timeout: 1)
        #expect(nothing.heartbeat == nil)
        #expect(nothing.failure == "\(TaskPortGuardChannelError.socket("connect", ENOENT))")
    }

    @Test func theRealPeerChecksSeeThisProcessAndRefuseIt() throws {
        let directory = Directory()
        let listener = try TaskPortGuardSocket.listen(at: directory.socket)
        defer { close(listener) }
        let client = try TaskPortGuardSocket.connect(to: directory.socket)
        defer { close(client) }
        // The kernel's record names this process on both ends.
        let token = try #require(TaskPortGuardPeer.auditToken(client))
        #expect(TaskPortGuardPeer.pid(token) == getpid())
        #expect(TaskPortGuardPeer.effectiveUID(client) == geteuid())
        // Not root and not signed as the guard; not signed as the provider either.
        #expect(!TaskPortGuardPeer.isGuard(client))
        #expect(!TaskPortGuardPeer.isProvider(client))
    }

    @Test func theSocketDirectoryMustBeOwnedAndWritableOnlyByItsOwner() throws {
        let directory = Directory()
        try TaskPortGuardSocket.prepareDirectory(directory.path, owner: geteuid())
        #expect(throws: TaskPortGuardChannelError.self) {
            try TaskPortGuardSocket.prepareDirectory(directory.path, owner: 0)
        }
        chmod(directory.path, 0o775)
        #expect(throws: TaskPortGuardChannelError.self) {
            try TaskPortGuardSocket.prepareDirectory(directory.path, owner: geteuid())
        }
        let link = directory.path + "-link"
        symlink(directory.path, link)
        defer { unlink(link) }
        #expect(throws: TaskPortGuardChannelError.self) { try TaskPortGuardSocket.prepareDirectory(link, owner: geteuid()) }
    }

    @Test func listeningReplacesOnlyAStaleSocket() throws {
        let directory = Directory()
        let first = try TaskPortGuardSocket.listen(at: directory.socket)
        close(first)
        let second = try TaskPortGuardSocket.listen(at: directory.socket)
        close(second)
        unlink(directory.socket)
        FileManager.default.createFile(atPath: directory.socket, contents: Data("keep".utf8))
        #expect(throws: TaskPortGuardChannelError.socket("bind", EADDRINUSE)) {
            try TaskPortGuardSocket.listen(at: directory.socket)
        }
        #expect(FileManager.default.contents(atPath: directory.socket) == Data("keep".utf8))
    }
}
