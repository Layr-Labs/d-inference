import Darwin
import Foundation
import Testing
@testable import ProviderCore

@Suite("APNs relay")
struct APNsRelayTests {
    private func relay(_ bridge: APNsBridge, expectedPID: pid_t? = nil) throws -> APNsRelayServer {
        let server = try APNsRelayServer(
            bridge: bridge,
            runDirectoryParent: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_APNS_RUN_PARENT"] ?? "/tmp",
            expectedPeerPID: expectedPID
        )
        try server.start()
        return server
    }

    @Test func forwardsTokenAndJSONAndRemovesPrivateSocket() async throws {
        let bridge = APNsBridge()
        let server = try relay(bridge, expectedPID: getpid())
        defer { server.stop() }
        let directory = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path
        var metadata = stat()
        try #require(lstat(directory, &metadata) == 0)
        #expect(metadata.st_mode & 0o777 == 0o700)
        try #require(lstat(server.socketPath, &metadata) == 0)
        #expect(metadata.st_mode & S_IFMT == S_IFSOCK)
        #expect(metadata.st_mode & 0o777 == 0o600)

        try await confirmation("Encrypted APNs dictionary arrived") { arrived in
            let (received, continuation) = AsyncStream<Void>.makeStream()
            bridge.setPushHandler { dictionary in
                #expect(dictionary["code_challenge"] as? String == "encrypted")
                #expect(bridge.currentDeviceToken() == "0123aAbB")
                arrived()
                continuation.yield()
                continuation.finish()
            }
            let client = try APNsRelayClient(socketPath: server.socketPath)
            try client.send(.deviceToken("0123aAbB"))
            try client.send(.remoteNotification(Data(#"{"code_challenge":"encrypted"}"#.utf8)))
            // Bound the wait even on a broken relay.
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in received { break }
                }
                group.addTask { try? await Task.sleep(for: .seconds(2)) }
                await group.next()
                group.cancelAll()
            }
        }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: server.socketPath))
        #expect(!FileManager.default.fileExists(atPath: directory))
    }

    @Test func refusesUnexpectedPeerPID() throws {
        let bridge = APNsBridge()
        let server = try relay(bridge, expectedPID: getppid())
        defer { server.stop() }
        try withRawSocket(server.socketPath) { fd in
            expectDisconnect(fd)
        }
        #expect(bridge.currentDeviceToken() == nil)
    }

    @Test(arguments: [
        Data("not JSON\n".utf8),
        Data(repeating: 0x20, count: 32_769),
        Data((#"{"deviceToken":{"_0":"123xyz"}}"# + "\n").utf8),
        Data((#"{"remoteNotification":{"_0":"W10="}}"# + "\n").utf8), // JSON array
    ])
    func rejectsMalformedAndOversizedFrames(_ frame: Data) throws {
        let bridge = APNsBridge()
        let server = try relay(bridge)
        defer { server.stop() }
        try withRawSocket(server.socketPath) { fd in
            try frame.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    try #require(written > 0)
                    offset += written
                }
            }
            expectDisconnect(fd)
        }
        #expect(bridge.currentDeviceToken() == nil)
    }

    @Test func clientRejectsInvalidMessagesAndInsecureSocketMode() throws {
        let server = try relay(APNsBridge())
        defer { server.stop() }
        let client = try APNsRelayClient(socketPath: server.socketPath)
        #expect(throws: (any Error).self) { try client.send(.deviceToken(String(repeating: "a", count: 257))) }
        #expect(throws: (any Error).self) { try client.send(.registrationFailed(String(repeating: "x", count: 513))) }
        #expect(throws: (any Error).self) { try client.send(.remoteNotification(Data(repeating: 0, count: 16_385))) }
        try #require(chmod(server.socketPath, 0o666) == 0)
        #expect(throws: (any Error).self) { try APNsRelayClient(socketPath: server.socketPath) }
    }

    @Test func stopTerminatesAndReapsOwnedHelper() throws {
        let server = try APNsRelayServer(
            bridge: APNsBridge(),
            runDirectoryParent: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_APNS_RUN_PARENT"] ?? "/tmp"
        )
        defer { server.stop() }
        let directory = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path
        let helper = URL(fileURLWithPath: directory + ".child")
        defer { unlink(helper.path) }
        try Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8).write(to: helper)
        try #require(chmod(helper.path, 0o700) == 0)
        let pid = try server.launch(helper.path, environment: [])
        #expect(getpgid(pid) == pid)
        server.stop()
        let result = waitpid(pid, nil, WNOHANG)
        let failure = errno
        #expect(result == -1 && failure == ECHILD)
    }

    private func expectDisconnect(_ fd: Int32) {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 2000) == 1 else {
            Issue.record("The server did not disconnect the peer")
            return
        }
        var byte: UInt8 = 0
        let count = read(fd, &byte, 1)
        #expect(count == 0 || (count == -1 && errno == ECONNRESET))
    }

    private func withRawSocket(_ path: String, body: (Int32) throws -> Void) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var enabled: Int32 = 1
        try #require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0)
        var address = sockaddr_un()
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8CString.map(UInt8.init(bitPattern:))) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        try #require(result == 0)
        try body(fd)
    }
}
