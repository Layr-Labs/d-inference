import DarkbloomTaskPortGuardCore
import Darwin
import Foundation
import Testing

@Suite("Task port guard serving gate")
struct TaskPortGuardGateTests {
    let active = TaskPortGuardHeartbeat(sequence: 4, endpointSecurity: .active, deniedControl: 1, deniedRead: 2)

    @Test(arguments: [true, false])
    func withoutAnEntitledGuardServingGoesOnAndTheGuardIsOnlyReported(enforced: Bool) {
        for installation in [TaskPortGuardInstallation.absent, .withoutEntitlement] {
            for heartbeat in [nil, active] {
                let status = TaskPortGuardGate.evaluate(installation: installation, heartbeat: heartbeat, enforced: enforced)
                #expect(!status.refusesServing)
                guard case .off = status else {
                    Issue.record("expected off, got \(status)")
                    continue
                }
            }
        }
    }

    @Test func anEntitledGuardWithAnActiveClientLetsServingGoOn() {
        let status = TaskPortGuardGate.evaluate(installation: .entitled, heartbeat: active, enforced: true)
        #expect(status == .active(deniedControl: 1, deniedRead: 2))
        #expect(status.detail == "active: 1 control and 2 read port request(s) for the provider denied")
    }

    @Test func anEntitledGuardWithoutAHeartbeatRefusesReleaseServing() {
        let status = TaskPortGuardGate.evaluate(installation: .entitled, heartbeat: nil,
                                                failure: "connect failed (errno 2)", enforced: true)
        #expect(status == .refused("no heartbeat from the guard (connect failed (errno 2))"))
    }

    @Test(arguments: [EndpointSecurityState.notEntitled, .notPermitted, .notPrivileged, .unavailable])
    func anEntitledGuardWhoseClientIsNotRunningRefusesReleaseServing(state: EndpointSecurityState) {
        let heartbeat = TaskPortGuardHeartbeat(sequence: 1, endpointSecurity: state)
        let status = TaskPortGuardGate.evaluate(installation: .entitled, heartbeat: heartbeat, enforced: true)
        #expect(status == .refused("the guard's Endpoint Security client is not running (\(state.rawValue))"))
    }

    @Test func anUnreadableGuardFailsClosed() {
        let status = TaskPortGuardGate.evaluate(installation: .unreadable("no code signature"), heartbeat: active,
                                                enforced: true)
        #expect(status == .refused("the installed guard can't be read (no code signature)"))
    }

    @Test func aDebugBuildReportsWhatAReleaseBuildWouldRefuse() {
        let status = TaskPortGuardGate.evaluate(installation: .entitled, heartbeat: nil, enforced: false)
        #expect(status == .off("no heartbeat from the guard; not enforced in this build"))
        #expect(!status.refusesServing)
    }

    @Test func installationReadsAMissingFileAsAbsent() throws {
        let path = NSTemporaryDirectory() + "absent-\(UUID().uuidString)"
        #expect(TaskPortGuardInstallation.read(path: path) == .absent)
    }

    @Test func installationRefusesAFileAnotherUserCouldHaveWritten() throws {
        let path = NSTemporaryDirectory() + "guard-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        defer { unlink(path) }
        // Owned by this (non-root) test user.
        #expect(TaskPortGuardInstallation.read(path: path) == .unreadable("not owned by root, or writable by others"))

        let link = path + ".link"
        #expect(symlink(path, link) == 0)
        defer { unlink(link) }
        #expect(TaskPortGuardInstallation.read(path: link) == .unreadable("not a regular file"))
    }

    @Test func installationRefusesRootOwnedCodeThatIsNotDarkbloomsGuard() {
        // Apple's own, root-owned and validly signed, but not under Darkbloom's requirement.
        #expect(TaskPortGuardInstallation.read(path: "/bin/ls") == .unreadable("not signed as Darkbloom's guard"))
    }
}
