import DarkbloomProcessHardening
import DarkbloomSigningIdentity
import DarkbloomTaskPortGuardCore
import Foundation
import OSLog
import Security

// Before anything else, as in every Darkbloom executable (ProcessStartupHardening).
ProcessStartupHardening.applyAtLaunch()
ProcessStartupHardening.reportIfRequested()

private let logger = Logger(subsystem: "io.darkbloom.task-port-guard", category: "main")

private func ownTeamID() -> String? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var information: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
            == errSecSuccess,
          let dictionary = information as? [String: Any] else { return nil }
    return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
}

guard geteuid() == 0 else {
    logger.fault("task port guard must run as root")
    exit(77)
}
guard ownTeamID() == DarkbloomSigningIdentity.teamID else {
    logger.fault("task port guard does not have the expected Darkbloom Developer ID identity")
    exit(78)
}

// Without Apple's entitlement (or Full Disk Access) the client isn't created; the guard still sends heartbeats that
// say so, which the provider reports.
private let counters = TaskPortGuardCounters()
private let endpointSecurity = TaskPortGuardEndpointSecurity(policy: TaskPortGuardIdentity.policy, counters: counters)
private let state = endpointSecurity.start()
logger.notice("Endpoint Security client: \(state.rawValue, privacy: .public)")

do {
    try TaskPortGuardSocket.prepareDirectory(TaskPortGuardIdentity.socketDirectory)
    let listener = try TaskPortGuardSocket.listen(at: TaskPortGuardIdentity.socketPath)
    let server = TaskPortGuardHeartbeatServer(listener: listener, verifyPeer: TaskPortGuardPeer.isProvider) { sequence in
        let denied = counters.snapshot
        return TaskPortGuardHeartbeat(sequence: sequence, endpointSecurity: state,
                                      deniedControl: denied.control, deniedRead: denied.read)
    }
    server.start()

    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termination.setEventHandler {
        server.stop()
        exit(0)
    }
    termination.resume()
    logger.notice("task port guard started")
    withExtendedLifetime((endpointSecurity, server, termination)) { dispatchMain() }
} catch {
    logger.fault("task port guard heartbeat socket failed: \(String(describing: error), privacy: .public)")
    exit(1)
}
