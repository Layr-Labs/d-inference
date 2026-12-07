// Copyright © 2026 Eigen Labs.
import Foundation
import Testing
@testable import ProviderCore

/// `DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE`: Only me's lifecycle loop writes its
/// mailbox status and daemon state on change, or every 2 s, instead of on every
/// 250 ms pass. The mailbox is still read every pass.
@Suite("Only me's lifecycle loop writes its state files on change", .serialized)
struct LifecycleStateWriteGateTests {
    private let key = LifecycleStateWriteGate.environmentKey

    @Test("off unless an on word, and forwarded to the job")
    func switchParsingAndForwarding() {
        #expect(key == "DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE")
        #expect(!LifecycleStateWriteGate.isEnabled(environment: [:]))
        for on in ["1", "on", " TRUE ", "Yes\n"] {
            #expect(LifecycleStateWriteGate.isEnabled(environment: [key: on]), "\(on.debugDescription)")
        }
        for off in ["", "0", "off", "false", "no", "2", "enabled"] {
            #expect(!LifecycleStateWriteGate.isEnabled(environment: [key: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    private func state(at writtenAt: Double, active: Bool = false,
                       lifecycle: ProviderDrainStatus = ProviderDrainStatus()) -> DaemonState {
        DaemonState(pid: 4242, version: "test", writtenAt: writtenAt, startedAt: 1_000,
            inferenceActive: active, runningRequests: [], lifecycle: lifecycle)
    }

    @Test("off: every pass writes both files")
    func offWritesEveryPass() {
        var gate = LifecycleStateWriteGate(enabled: false)
        for pass in 0..<4 {
            let now = 2_000 + Double(pass) * 0.25
            #expect(gate.shouldWrite(ProviderDrainStatus(), now: now))
            #expect(gate.shouldWrite(state(at: now)))
        }
    }

    @Test("on: the state is written on change or after 2 s, never for writtenAt alone")
    func stateOnChangeOrRefresh() {
        var gate = LifecycleStateWriteGate(enabled: true)
        #expect(gate.shouldWrite(state(at: 2_000)))
        #expect(!gate.shouldWrite(state(at: 2_000.25)))
        #expect(!gate.shouldWrite(state(at: 2_001.75)))
        #expect(gate.shouldWrite(state(at: 2_002)), "the refresh")
        #expect(!gate.shouldWrite(state(at: 2_002.25)))
        #expect(gate.shouldWrite(state(at: 2_002.5, active: true)), "a change goes out at once")
        #expect(!gate.shouldWrite(state(at: 2_002.75, active: true)))
        #expect(gate.shouldWrite(state(at: 2_003, active: true,
            lifecycle: ProviderDrainStatus(requestID: "r", outcome: .draining, remaining: 1))))
        #expect(gate.shouldWrite(state(at: 2_002.9, active: true,
            lifecycle: ProviderDrainStatus(requestID: "r", outcome: .draining, remaining: 1))),
            "a clock that went back writes")
    }

    @Test("on: the status is written on change or after 2 s, and again after a failed write")
    func statusOnChangeOrRefresh() {
        var gate = LifecycleStateWriteGate(enabled: true)
        let serving = ProviderDrainStatus()
        let draining = ProviderDrainStatus(requestID: "r", outcome: .draining, remaining: 2)
        #expect(gate.shouldWrite(serving, now: 2_000))
        #expect(!gate.shouldWrite(serving, now: 2_000.25))
        #expect(gate.shouldWrite(serving, now: 2_002), "the refresh")
        #expect(gate.shouldWrite(draining, now: 2_002.25), "a change goes out at once")
        #expect(!gate.shouldWrite(draining, now: 2_002.5))
        gate.statusWriteFailed()
        #expect(gate.shouldWrite(draining, now: 2_002.75))
        var fewer = draining
        fewer.remaining = 1
        #expect(gate.shouldWrite(fewer, now: 2_003))
    }

    private func lifecycleRoot() throws -> (root: URL, lifecycle: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lifecycle = root.appendingPathComponent("lifecycle", isDirectory: true)
        try FileManager.default.createDirectory(at: lifecycle, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return (root, lifecycle)
    }

    @Test("on: an idle server leaves its state file alone between refreshes and writes a change at once")
    func idleServerWritesOnChange() async throws {
        let (root, _) = try lifecycleRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = StandaloneServer(config: .init(port: 0))
        let stateFile = root.appendingPathComponent("state.json")
        await server.startLifecycleControl(stateFile: stateFile, writeOnChange: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while DaemonStateFile.read(from: stateFile) == nil && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let first = try #require(DaemonStateFile.read(from: stateFile))
        #expect(first.inferenceActive == false)
        // Four passes with nothing changed: no rewrite before the 2 s refresh.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(DaemonStateFile.read(from: stateFile)?.writtenAt == first.writtenAt)

        let lease = try server.responseTracker.admit()
        let admitted = ContinuousClock.now
        while DaemonStateFile.read(from: stateFile)?.inferenceActive != true && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let changed = try #require(DaemonStateFile.read(from: stateFile))
        #expect(changed.inferenceActive)
        #expect(changed.writtenAt - first.writtenAt < LifecycleStateWriteGate.refreshSeconds,
            "written for the change, not by the refresh")
        #expect(ContinuousClock.now - admitted < .seconds(1))
        lease.release()
        await server.stop()
    }

    @Test("on: a stop is still accepted within a pass and its drain status reaches the mailbox")
    func drainStillPublishes() async throws {
        let (root, lifecycleDirectory) = try lifecycleRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = StandaloneServer(config: .init(port: 0))
        let lease = try server.responseTracker.admit()
        let stateFile = root.appendingPathComponent("state.json")
        let mailbox = LifecycleMailbox(identity: try #require(ProcessIdentity.current()), directory: lifecycleDirectory)
        await server.startLifecycleControl(stateFile: stateFile, writeOnChange: true)
        let request = ProviderDrainRequest(target: mailbox.identity, timeoutSeconds: 3)
        try mailbox.writeRequest(request)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while mailbox.readStatus()?.outcome != .draining && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(mailbox.readStatus()?.remaining == 1)
        #expect(throws: (any Error).self) { try server.responseTracker.admit() }
        lease.release()
        while mailbox.readStatus()?.outcome != .drained && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(mailbox.readStatus()?.requestID == request.id)
        #expect(mailbox.readStatus()?.outcome == .drained)
        // The same pass writes the state just after the status.
        while DaemonStateFile.read(from: stateFile)?.lifecycle?.outcome != .drained && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(DaemonStateFile.read(from: stateFile)?.lifecycle?.outcome == .drained)
        await server.stop()
    }
}
