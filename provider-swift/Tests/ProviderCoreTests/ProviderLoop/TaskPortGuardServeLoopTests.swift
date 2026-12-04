import DarkbloomTaskPortGuardCore
import Darwin
import Foundation
import Testing
@testable import ProviderCore

/// The serve loop with a required task port guard: no registration without
/// its heartbeat, registration once it arrives, and admission closed with no
/// new registration when it stops while serving. The guard here is a
/// heartbeat server on a temporary socket, with the peer checks replaced.
@Suite("Task port guard in the serve loop", .serialized)
struct TaskPortGuardServeLoopTests {
    static let settle: Duration = .seconds(60)

    final class Guard: @unchecked Sendable {
        let directory = NSTemporaryDirectory() + "tpg-\(UUID().uuidString.prefix(8))"
        var socket: String { directory + "/h.sock" }
        private var server: TaskPortGuardHeartbeatServer?

        init() { mkdir(directory, 0o755) }

        func start() throws {
            let listener = try TaskPortGuardSocket.listen(at: socket)
            let server = TaskPortGuardHeartbeatServer(listener: listener, interval: 0.1, verifyPeer: { _ in true }) {
                TaskPortGuardHeartbeat(sequence: $0, endpointSecurity: .active)
            }
            server.start()
            self.server = server
        }

        func stop() {
            server?.stop()
            server = nil
        }

        func monitor(_ installation: TaskPortGuardInstallation = .entitled) -> TaskPortGuardMonitor {
            TaskPortGuardMonitor(installation: installation, enforced: true,
                                 link: TaskPortGuardLink(socketPath: socket, staleAfter: 0.5, retryDelay: 0.1,
                                                         verifyPeer: { _ in true }))
        }

        deinit {
            stop()
            unlink(socket)
            rmdir(directory)
        }
    }

    private func withLoop(_ monitor: TaskPortGuardMonitor,
                          _ body: (ServeLoopFixture, Task<Void, Error>) async throws -> Void) async throws {
        let fixture = try await ServeLoopFixture.make()
        #if DEBUG
        await fixture.loop.setTaskPortGuardForTesting(monitor)
        #endif
        let task = fixture.start()
        do {
            try await body(fixture, task)
        } catch {
            await fixture.stop(task)
            throw error
        }
        await fixture.stop(task)
    }

    @Test func aRequiredGuardWithoutAHeartbeatKeepsTheProviderFromRegisteringUntilItArrives() async throws {
        let guardian = Guard()
        try await withLoop(guardian.monitor()) { fixture, _ in
            #expect(try await fixture.mock.awaitFirstRegister(timeout: .seconds(3)) == nil)
            #expect(fixture.mock.snapshot().registerFrames.isEmpty, "no registration without the heartbeat")
            await #expect(throws: TaskPortGuardMissing.self) { try await fixture.loop.requireTaskPortGuardBeforeConnectingForTesting() }

            try guardian.start()
            _ = try await fixture.awaitRegistration()
            try await fixture.loop.requireTaskPortGuardBeforeConnectingForTesting()
        }
    }

    @Test func aGuardThatStopsWhileServingClosesAdmissionAndBlocksTheNextRegistration() async throws {
        let guardian = Guard()
        try guardian.start()
        try await withLoop(guardian.monitor()) { fixture, _ in
            _ = try await fixture.awaitRegistration()
            #expect(await fixture.loop.taskPortGuardWatchIsRunning)

            guardian.stop()
            // The watch looks every five seconds; the planned reconnect then drains and reconnects, and that
            // connection's attempt fails at the gate.
            let tracker = await fixture.loop.localResponseTracker
            let deadline = ContinuousClock.now.advanced(by: Self.settle)
            while (try? tracker.admit().release()) != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(throws: (any Error).self, "admission closed") { try tracker.admit().release() }
            try await Task.sleep(for: .seconds(3))
            #expect(fixture.mock.snapshot().registers.count == 1, "no registration while the heartbeat is missing")

            try guardian.start()
            let snapshot = try await fixture.mock.waitForSnapshot(timeout: Self.settle) { $0.registers.count >= 2 }
            #expect(snapshot != nil, "the heartbeat's return lets the provider register again")
        }
    }

    @Test func aGuardThatIsNotRequiredDoesNotHoldRegistration() async throws {
        let guardian = Guard()
        try await withLoop(guardian.monitor(.withoutEntitlement)) { fixture, _ in
            _ = try await fixture.awaitRegistration()
        }
    }
}
