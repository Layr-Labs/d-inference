import Foundation
import Darwin
import Testing
@testable import ProviderCore

@Suite("ProcessLifecycle PID lock")
struct ProcessLifecycleTests {
    @Test func terminationRefusesChangedOrUnreadableIdentityDuringTokenLookup() throws {
        let owner = ProcessIdentity(pid: 741, startTimeMicros: 21)
        let reused = ProcessIdentity(pid: 741, startTimeMicros: 22)
        var token = audit_token_t()
        token.val.5 = 741
        token.val.7 = 42
        for after in [reused, nil] as [ProcessIdentity?] {
            var live: ProcessIdentity? = owner
            let result = ProcessLifecycle.terminationToken(for: owner, read: { _ in live },
                tokenForPID: { _ in live = after; return token })
            #expect(result == nil)
        }
        #expect(ProcessLifecycle.terminationToken(for: owner, read: { _ in owner }, tokenForPID: { _ in nil }) == nil)
        let confirmed = try #require(ProcessLifecycle.terminationToken(for: owner, read: { _ in owner },
                                                                       tokenForPID: { _ in token }))
        #expect(confirmed.val.7 == 42)
    }


    private func tempPIDFile() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("test-darkbloom-pid-\(UUID().uuidString).pid")
    }

    @Test("acquire writes our PID")
    func acquireWritesPID() throws {
        let pidFile = tempPIDFile()
        defer { ProcessLifecycle.releaseSingleInstanceLock(at: pidFile) }

        try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile)
        let written = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(written == "\(ProcessInfo.processInfo.processIdentifier)")
    }

    @Test("release deletes the PID file")
    func releaseDeletesFile() throws {
        let pidFile = tempPIDFile()
        try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile)
        #expect(FileManager.default.fileExists(atPath: pidFile.path))

        ProcessLifecycle.releaseSingleInstanceLock(at: pidFile)
        #expect(!FileManager.default.fileExists(atPath: pidFile.path))
    }

    @Test("acquire over a stale PID file overwrites it")
    func acquireOverStalePIDOverwrites() throws {
        let pidFile = tempPIDFile()
        defer { ProcessLifecycle.releaseSingleInstanceLock(at: pidFile) }

        // Write a clearly-stale PID: 1 (init) is alive, but won't be us.
        try "999999\n".write(to: pidFile, atomically: true, encoding: .utf8)
        // 999999 won't be alive -- kill(999999, 0) returns ESRCH -- so the
        // acquire path skips the kill and just overwrites.
        try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile)

        let written = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(written == "\(ProcessInfo.processInfo.processIdentifier)")
    }

    @Test("a rollback's start hold keeps every provider start out until it is released")
    func startHoldExcludesProviderStart() throws {
        let pidFile = tempPIDFile()
        defer { ProcessLifecycle.releaseSingleInstanceLock(at: pidFile) }

        let hold = try #require(try ProcessLifecycle.holdStartsOut(operation: "operator-rollback", at: pidFile).lock)
        #expect(throws: UpdateProcessLock.LockError.self) { try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile) }
        hold.release()
        try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile)
        // A running provider keeps the rollback's hold out in turn, and names itself.
        guard case .busy(let owner) = try ProcessLifecycle.holdStartsOut(operation: "operator-rollback", at: pidFile) else {
            Issue.record("the rollback took a running provider's instance lock"); return
        }
        #expect(owner?.processIdentity == ProcessIdentity.current())
        #expect(owner?.operation == "provider-instance")
    }

    @Test("acquire is idempotent for the running process")
    func acquireIdempotent() throws {
        let pidFile = tempPIDFile()
        defer { ProcessLifecycle.releaseSingleInstanceLock(at: pidFile) }

        try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile)
        try ProcessLifecycle.acquireSingleInstanceLock(at: pidFile)
        // Should not throw, file should still contain our PID.
        let written = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(written == "\(ProcessInfo.processInfo.processIdentifier)")
    }

    @Test("standalone and connected launches share one locked housekeeping pass")
    func mediaServingLockOrdersHousekeeping() throws {
        for launchMode in ["standalone", "coordinator-connected"] {
            let expectedPIDFile = tempPIDFile()
            var events: [String] = []
            var telemetryPurgeCount = 0
            var videoPurgeCount = 0

            let acquired = ProcessLifecycle.acquireMediaServingLock(
                acquireLock: {
                    events.append("lock")
                    return expectedPIDFile
                },
                purgeLegacyTelemetryQueue: {
                    events.append("telemetry")
                    telemetryPurgeCount += 1
                },
                purgeLegacyVideoFiles: {
                    events.append("video")
                    videoPurgeCount += 1
                })

            #expect(acquired == expectedPIDFile, "failed mode: \(launchMode)")
            #expect(
                events == ["lock", "telemetry", "video"],
                "failed mode: \(launchMode)")
            #expect(telemetryPurgeCount == 1, "failed mode: \(launchMode)")
            #expect(videoPurgeCount == 1, "failed mode: \(launchMode)")
        }
    }

    @Test("failed media-serving lock acquisition cannot purge legacy artifacts")
    func mediaServingLockFailureSkipsHousekeeping() {
        struct LockFailure: Error {}
        var telemetryPurgeCount = 0
        var videoPurgeCount = 0

        #expect(throws: LockFailure.self) {
            try ProcessLifecycle.acquireMediaServingLock(
                acquireLock: {
                    throw LockFailure()
                },
                purgeLegacyTelemetryQueue: {
                    telemetryPurgeCount += 1
                },
                purgeLegacyVideoFiles: {
                    videoPurgeCount += 1
                })
        }
        #expect(telemetryPurgeCount == 0)
        #expect(videoPurgeCount == 0)
    }
}


@Test func reusedLivePIDDoesNotBlockLockAcquisition() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    defer { process.terminate(); process.waitUntilExit() }
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pid")
    let statePath = path.appendingPathExtension("state")
    defer {
        try? FileManager.default.removeItem(at: path)
        try? FileManager.default.removeItem(at: path.appendingPathExtension("lock"))
        try? FileManager.default.removeItem(at: statePath)
    }
    try "\(process.processIdentifier)\n".write(to: path, atomically: true, encoding: .utf8)
    let live = try #require(ProcessIdentity.read(pid: process.processIdentifier))
    let stale = ProcessIdentity(pid: live.pid, startTimeMicros: live.startTimeMicros - 1)
    DaemonStateFile.write(.init(pid: stale.pid, processIdentity: stale, version: "old",
                                writtenAt: 0, startedAt: 0), to: statePath)
    try ProcessLifecycle.acquireSingleInstanceLock(at: path, stateFile: statePath)
    #expect(process.isRunning)
    #expect(ProcessLifecycle.existingPID(at: path) == getpid())
    ProcessLifecycle.releaseSingleInstanceLock(at: path)
    #expect(ProcessLifecycle.existingPID(at: path) == nil)
}

@Test func confirmedLegacyPIDOwnerIsPreserved() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["30"]
    try process.run()
    defer { process.terminate(); process.waitUntilExit() }
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pid")
    let statePath = path.appendingPathExtension("state")
    defer {
        try? FileManager.default.removeItem(at: path)
        try? FileManager.default.removeItem(at: path.appendingPathExtension("lock"))
        try? FileManager.default.removeItem(at: statePath)
    }
    let identity = try #require(ProcessIdentity.read(pid: process.processIdentifier))
    try "\(identity.pid)\n".write(to: path, atomically: true, encoding: .utf8)
    DaemonStateFile.write(.init(pid: identity.pid, processIdentity: identity, version: "test",
                                writtenAt: Date().timeIntervalSince1970, startedAt: 0), to: statePath)
    #expect(throws: ProcessLifecycle.InstanceError.self) {
        try ProcessLifecycle.acquireSingleInstanceLock(at: path, stateFile: statePath)
    }
    #expect(process.isRunning)
    #expect(ProcessLifecycle.existingPID(at: path) == identity.pid)
}

@Test func launchdRecoverySnapshotPreservesDisabledOverrides() {
    let states = ServiceRecoverySnapshot.enabledStates(labels: ["provider", "watchdog", "absent"],
        output: "disabled services = { \"provider\" => false \"watchdog\" => true }")
    #expect(states == ["provider": true, "watchdog": false, "absent": true])
    let modern = ServiceRecoverySnapshot.enabledStates(labels: ["provider", "watchdog"],
        output: "disabled services = { \"provider\" => enabled \"watchdog\" => disabled }")
    #expect(modern == ["provider": true, "watchdog": false])
}

/// A self-update or App Attest restart of a provider that launchd runs goes
/// through launchd; any other provider keeps the in-place exec. The route
/// follows launchd's record of the job, which names one exact process.
@Test func relaunchRouteUsesLaunchdOnlyForTheLaunchdJobItself() {
    let current = ProcessIdentity(pid: 4242, startTimeMicros: 1_000_000)
    #expect(LaunchAgent.isJob(current, current: current))
    // A foreground `start` beside a loaded agent, or a child of the job (a
    // cluster member inherits XPC_SERVICE_NAME), must not hand its work to the agent.
    #expect(!LaunchAgent.isJob(ProcessIdentity(pid: 4243, startTimeMicros: 1_000_000), current: current))
    // Same PID, another process: PID reuse never counts.
    #expect(!LaunchAgent.isJob(ProcessIdentity(pid: 4242, startTimeMicros: 2_000_000), current: current))
    // No loaded job (launchctl print fails) or no readable identity.
    #expect(!LaunchAgent.isJob(nil, current: current))
    #expect(!LaunchAgent.isJob(current, current: nil))
}
