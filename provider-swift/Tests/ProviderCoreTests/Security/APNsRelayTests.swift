import Darwin
import Foundation
import os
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

    @Test func earlyExitBeforeConnectingReapsChildRemovesSocketAndReportsUnavailable() async throws {
        let bridge = APNsBridge()
        bridge.setRelayAvailable(true)
        let unavailableCount = OSAllocatedUnfairLock(initialState: 0)
        let (unavailable, unavailableContinuation) = AsyncStream<Void>.makeStream()
        let server = try APNsRelayServer(
            bridge: bridge,
            runDirectoryParent: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_APNS_RUN_PARENT"] ?? "/tmp",
            onUnavailable: {
                unavailableCount.withLock { $0 += 1 }
                unavailableContinuation.yield()
                unavailableContinuation.finish()
            }
        )
        defer { server.stop() }
        let directory = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path
        let helper = URL(fileURLWithPath: directory + ".early-exit")
        defer { unlink(helper.path) }
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try #require(chmod(helper.path, 0o700) == 0)

        let pid = try server.launch(helper.path, environment: [])
        let notified = await waitForEvent(unavailable, timeout: .seconds(3))
        #expect(notified)
        #expect(unavailableCount.withLock { $0 } == 1)
        #expect(!server.isAvailable)
        #expect(bridge.isRelayUnavailable)
        #expect(!FileManager.default.fileExists(atPath: server.socketPath))
        #expect(!FileManager.default.fileExists(atPath: directory))
        let result = waitpid(pid, nil, WNOHANG)
        let failure = errno
        #expect(result == -1 && failure == ECHILD)

        // Subsequent stop() must be a safe no-op and never double-report.
        server.stop()
        #expect(unavailableCount.withLock { $0 } == 1)
    }

    @Test func eofAfterConnectingDeliversTokenReapsChildAndRemovesSocket() async throws {
        let bridge = APNsBridge()
        bridge.setRelayAvailable(true)
        let (tokenArrived, tokenContinuation) = AsyncStream<Void>.makeStream()
        bridge.trackDeviceToken { present in
            guard present else { return }
            tokenContinuation.yield()
            tokenContinuation.finish()
        }
        let unavailableCount = OSAllocatedUnfairLock(initialState: 0)
        let (unavailable, unavailableContinuation) = AsyncStream<Void>.makeStream()
        let server = try APNsRelayServer(
            bridge: bridge,
            runDirectoryParent: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_APNS_RUN_PARENT"] ?? "/tmp",
            onUnavailable: {
                unavailableCount.withLock { $0 += 1 }
                unavailableContinuation.yield()
                unavailableContinuation.finish()
            }
        )
        defer { server.stop() }
        let directory = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path
        let helper = URL(fileURLWithPath: directory + ".eof-exit")
        defer { unlink(helper.path) }
        // Keep the socket open until the server accepts (verifying LOCAL_PEERPID)
        // and delivers the token, then close (EOF) and exit cleanly on SIGUSR1.
        let script = """
        #!/usr/bin/python3
        import os, signal, socket
        signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1})
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(os.environ["DARKBLOOM_APNS_RELAY_SOCKET"])
        sock.sendall(b'{"deviceToken":{"_0":"deadbeef01"}}\\n')
        signal.sigwait({signal.SIGUSR1})
        sock.close()
        """
        try Data(script.utf8).write(to: helper)
        try #require(chmod(helper.path, 0o700) == 0)

        let pid = try server.launch(
            helper.path,
            environment: ["DARKBLOOM_APNS_RELAY_SOCKET=\(server.socketPath)", "PATH=/usr/bin:/bin"]
        )
        let delivered = await waitForEvent(tokenArrived, timeout: .seconds(3))
        #expect(delivered)
        #expect(bridge.currentDeviceToken() == "deadbeef01")
        try #require(kill(pid, SIGUSR1) == 0)

        let notified = await waitForEvent(unavailable, timeout: .seconds(3))
        #expect(notified)
        #expect(unavailableCount.withLock { $0 } == 1)
        #expect(!server.isAvailable)
        #expect(bridge.isRelayUnavailable)
        #expect(!FileManager.default.fileExists(atPath: server.socketPath))
        #expect(!FileManager.default.fileExists(atPath: directory))
        let result = waitpid(pid, nil, WNOHANG)
        let failure = errno
        #expect(result == -1 && failure == ECHILD)
    }

    @Test func childExitRacingStopReapsExactlyOnce() throws {
        for iteration in 0..<20 {
            let unavailableCount = OSAllocatedUnfairLock(initialState: 0)
            let server = try APNsRelayServer(
                bridge: APNsBridge(),
                runDirectoryParent: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_APNS_RUN_PARENT"] ?? "/tmp",
                onUnavailable: { unavailableCount.withLock { $0 += 1 } }
            )
            let directory = URL(fileURLWithPath: server.socketPath).deletingLastPathComponent().path
            let helper = URL(fileURLWithPath: directory + ".race-\(iteration)")
            defer { unlink(helper.path) }
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
            try #require(chmod(helper.path, 0o700) == 0)

            let pid = try server.launch(helper.path, environment: [])
            if iteration % 2 == 1 { usleep(1_000) }
            server.stop()

            let result = waitpid(pid, nil, WNOHANG)
            let failure = errno
            #expect(result == -1 && failure == ECHILD)
            #expect(!server.isAvailable)
            #expect(!FileManager.default.fileExists(atPath: server.socketPath))
            #expect(!FileManager.default.fileExists(atPath: directory))
            #expect(unavailableCount.withLock { $0 } <= 1)
        }
    }

    @Test func absentRelaySkipsStartupAndLateTokenWaits() async throws {
        let loop = try makeProviderLoop(apnsRelayAvailable: false)
        let bridge = APNsBridge()
        await loop.setAPNsBridgeForTesting(bridge, relayAvailable: false)

        let sleepCalls = OSAllocatedUnfairLock(initialState: 0)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let token = await loop.startupAPNsDeviceToken(
            usesHostServices: true,
            now: { fixedNow },
            sleep: { _ in sleepCalls.withLock { $0 += 1 } }
        )
        #expect(token == nil)
        #expect(sleepCalls.withLock { $0 } == 0)

        await loop.startLateAPNsTokenWatcher(
            usesHostServices: true,
            currentToken: nil,
            now: { fixedNow },
            sleep: { _ in sleepCalls.withLock { $0 += 1 } }
        )
        #expect(await !loop.hasLateAPNsTokenWatcherForTesting())
        #expect(sleepCalls.withLock { $0 } == 0)
    }

    @Test func lateTokenArrivesWhenRelayIsRunning() async throws {
        let loop = try makeProviderLoop(apnsRelayAvailable: true)
        let bridge = APNsBridge()
        bridge.setRelayAvailable(true)
        await loop.setAPNsBridgeForTesting(bridge, relayAvailable: true)

        let fakeClock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let startupSleeps = OSAllocatedUnfairLock(initialState: 0)
        let startupToken = await loop.startupAPNsDeviceToken(
            usesHostServices: true,
            now: { fakeClock.withLock { $0 } },
            sleep: { _ in
                startupSleeps.withLock { $0 += 1 }
                fakeClock.withLock { $0 = $0.addingTimeInterval(1) }
            }
        )
        #expect(startupToken == nil)
        #expect(startupSleeps.withLock { $0 } == Int(ProviderLoop.apnsStartupTokenWaitSeconds))

        let (delivered, deliveredContinuation) = AsyncStream<String>.makeStream()
        let lateSleeps = OSAllocatedUnfairLock(initialState: 0)
        await loop.startLateAPNsTokenWatcher(
            usesHostServices: true,
            currentToken: nil,
            now: { fakeClock.withLock { $0 } },
            sleep: { _ in
                let tick = lateSleeps.withLock { count -> Int in
                    count += 1
                    return count
                }
                fakeClock.withLock { $0 = $0.addingTimeInterval(1) }
                if tick == 3 { bridge.setDeviceToken("cafe0123") }
            },
            onLateToken: { token in
                deliveredContinuation.yield(token)
                deliveredContinuation.finish()
            }
        )
        #expect(await loop.hasLateAPNsTokenWatcherForTesting())

        var received: String?
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                for await token in delivered { return token }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            received = await group.next() ?? nil
            group.cancelAll()
        }
        #expect(received == "cafe0123")
        await loop.cancelLateAPNsTokenWatcher()
        #expect(await !loop.hasLateAPNsTokenWatcherForTesting())
    }

    @Test func cancelledWaitExitsImmediatelyWithoutSpinning() async throws {
        // Direct APNsBridge cancellation with frozen clock (never reaches deadline).
        let bridge = APNsBridge()
        bridge.setRelayAvailable(true)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let directSleeps = OSAllocatedUnfairLock(initialState: 0)
        let (enteredSleep, enteredContinuation) = AsyncStream<Void>.makeStream()
        let waitTask = Task {
            await bridge.awaitDeviceToken(
                timeoutSeconds: 60,
                now: { fixedNow },
                sleep: { _ in
                    directSleeps.withLock { $0 += 1 }
                    enteredContinuation.yield()
                    enteredContinuation.finish()
                    try await Task.sleep(for: .seconds(60))
                }
            )
        }
        let started = await waitForEvent(enteredSleep, timeout: .seconds(2))
        #expect(started)
        waitTask.cancel()
        let directResult = await waitTask.value
        #expect(directResult == nil)
        #expect(directSleeps.withLock { $0 } == 1)

        // ProviderLoop late-token watcher cancellation via cancelLateAPNsTokenWatcher().
        let loop = try makeProviderLoop(apnsRelayAvailable: true)
        await loop.setAPNsBridgeForTesting(bridge, relayAvailable: true)
        let watcherSleeps = OSAllocatedUnfairLock(initialState: 0)
        let lateCallbackFired = OSAllocatedUnfairLock(initialState: false)
        let (watcherEntered, watcherEnteredContinuation) = AsyncStream<Void>.makeStream()
        await loop.startLateAPNsTokenWatcher(
            usesHostServices: true,
            currentToken: nil,
            now: { fixedNow },
            sleep: { _ in
                watcherSleeps.withLock { $0 += 1 }
                watcherEnteredContinuation.yield()
                watcherEnteredContinuation.finish()
                try await Task.sleep(for: .seconds(60))
            },
            onLateToken: { _ in lateCallbackFired.withLock { $0 = true } }
        )
        #expect(await loop.hasLateAPNsTokenWatcherForTesting())
        let watcherStarted = await waitForEvent(watcherEntered, timeout: .seconds(2))
        #expect(watcherStarted)
        let watcherTask = await loop.apnsLateTokenTask
        await loop.cancelLateAPNsTokenWatcher()
        #expect(await !loop.hasLateAPNsTokenWatcherForTesting())
        await watcherTask?.value
        #expect(watcherSleeps.withLock { $0 } == 1)
        #expect(lateCallbackFired.withLock { !$0 })
    }

    @Test func relayUnavailableEndsDeviceTokenWaitImmediately() async {
        let bridge = APNsBridge()
        bridge.setRelayAvailable(true)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let ticks = OSAllocatedUnfairLock(initialState: 0)
        let token = await bridge.awaitDeviceToken(
            timeoutSeconds: 60,
            now: { fixedNow },
            sleep: { _ in
                let count = ticks.withLock { state -> Int in
                    state += 1
                    return state
                }
                if count == 2 { bridge.setRelayAvailable(false) }
            }
        )
        #expect(token == nil)
        #expect(ticks.withLock { $0 } == 2)
    }

    private func makeProviderLoop(apnsRelayAvailable: Bool) throws -> ProviderLoop {
        try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0/unused",
                hardware: HardwareInfo(
                    machineModel: "Mac16,5",
                    chipName: "Apple M4 Max",
                    chipFamily: .m4,
                    chipTier: .max,
                    memoryGb: 128,
                    memoryAvailableGb: 124,
                    cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                    gpuCores: 40,
                    memoryBandwidthGbs: 546
                ),
                models: [],
                config: ProviderConfig(provider: ProviderSettings(name: "apns-relay-test")),
                apnsRelayAvailable: apnsRelayAvailable
            ),
            attestationSigner: nil
        )
    }

    private func waitForEvent(_ stream: AsyncStream<Void>, timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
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
