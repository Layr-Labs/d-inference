import Darwin
import Foundation
import ProviderAppAttest
import ProviderCore

/// App Attest evidence appended to the user-initiated `darkbloom report`:
/// the daemon's last local App Attest snapshot, the APNs push history
/// summary and closed-pattern devicecheckd log matches. All closed fields;
/// nothing here is sent without the operator running `darkbloom report`.
enum ReportAppAttestEvidence {
    struct Snapshot: Encodable {
        let source = "darkbloom.app_attest_state"
        let appAttest: AppAttestLocalStatus?
        let pushHistory: AppAttestPushHistory
    }

    /// snake_case throughout, matching the daemon state file and the wire.
    static func snapshotLine(state: DaemonState?, pushHistory: APNsPushHistory, now: Date) -> Data {
        let snapshot = Snapshot(appAttest: state?.appAttest?.resolvingKeyHistoryAges(at: now.timeIntervalSince1970),
                                pushHistory: pushHistory.summary(deviceTokenPresent: pushHistory.deviceTokenPresent, now: now))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard var data = try? encoder.encode(snapshot) else { return Data() }
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// Under `sudo darkbloom report`, read the invoking user's daemon files
    /// rather than root's. Only the system log needs elevation.
    /// Returns that user's home, or nil when not running under sudo.
    @discardableResult
    static func adoptInvokingUserFiles(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard getuid() == 0, let user = environment["SUDO_USER"], !user.isEmpty, user != "root",
              let entry = getpwnam(user), let dir = entry.pointee.pw_dir else { return nil }
        let home = URL(fileURLWithPath: String(cString: dir))
        let darkbloom = BuildEnvironment.current.installDirectory(home: home)
        if LocationOverride.daemonStateFile.value(environment: environment) == nil {
            LocationOverride.daemonStateFile.assign(darkbloom.appendingPathComponent("daemon-state.json").path)
        }
        return home
    }

    /// Sudo reports read the invoking user's credential but never write auth
    /// files as root.
    static func authToken(invokingHome: URL?, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let invokingHome else { return AuthTokenStore.load() }
        return AuthTokenStore.loadReadOnly(home: invokingHome,
                                           overridePath: LocationOverride.authTokenPath.value(environment: environment))
    }

    static func authTokenIssuer(
        for token: String, invokingHome: URL?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let invokingHome else { return AuthTokenStore.issuer(for: token) }
        return AuthTokenStore.issuerReadOnly(
            for: token, home: invokingHome, overridePath: LocationOverride.authTokenPath.value(environment: environment))
    }

    /// The provider config a report reads: an explicit `--config` wins; under
    /// sudo, the invoking user's config, so the report and that user's token
    /// go to their coordinator rather than root's default one.
    static func configPath(explicit: String?, invokingHome: URL?) -> String? {
        explicit ?? invokingHome.map { ConfigManager.defaultConfigPath(home: $0).path }
    }
}
