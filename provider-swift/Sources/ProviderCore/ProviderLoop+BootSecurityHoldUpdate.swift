import Foundation
import os

private let holdUpdateLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

/// A Mac whose boot security keeps Darkbloom serving off
/// (`holdWithoutDarkbloomServing`) still looks for a newer release, so a fixed
/// release reaches it without its operator. This process's start already
/// looked once (`runStartupAutoUpdate`), so the hold looks after the
/// auto-update monitor's first delay and then on its interval. When a newer
/// release, or one installed and not yet running, is there, it restarts the
/// service through launchd: the next start installs it before it would serve,
/// and this process never registers.
extension ProviderLoop {
    /// What a held Mac does with one release check.
    enum BootSecurityHoldUpdateStep: Equatable, Sendable {
        case keepHolding
        case restartForRelease(String)
    }

    static func bootSecurityHoldUpdateStep(_ result: UpdateCheckResult) -> BootSecurityHoldUpdateStep {
        switch result {
        case .updateAvailable(_, let latest): .restartForRelease(latest.version)
        case .restartRequired(_, let installed): .restartForRelease(installed)
        case .upToDate, .quarantined, .checkFailed: .keepHolding
        }
    }

    /// The hold's release checks, or nil where automatic updates are off (as
    /// for `startAutoUpdateMonitor`) or for a cluster member, which never
    /// relaunches its binary unattended. The caller cancels the task when the
    /// hold ends.
    internal func startBootSecurityHoldUpdateChecks() -> Task<Void, Never>? {
        guard !isClusterMember, loopConfig.config.provider.autoUpdate,
              ProcessInfo.processInfo.environment["DARKBLOOM_NO_UPDATE_CHECK"] == nil else { return nil }
        let coordinatorURL = loopConfig.coordinatorURL
        return Task.detached {
            await Self.runBootSecurityHoldUpdateChecks(
                initialDelay: Self.autoUpdateInitialDelay,
                interval: Self.autoUpdateInterval,
                check: { await SelfUpdater(coordinatorBaseURL: coordinatorURL).checkForUpdate() },
                restart: { try ProcessLifecycle.restartAfterUpdate() })
        }
    }

    /// The hold's checks with their waits, check and restart injected: wait,
    /// check, and restart for a newer release; keep holding otherwise. A failed
    /// restart is logged and the next check tries again.
    static func runBootSecurityHoldUpdateChecks(
        initialDelay: Duration,
        interval: Duration,
        check: @Sendable () async -> UpdateCheckResult,
        restart: @Sendable () throws -> Void,
        sleep: @Sendable (Duration) async -> Void = { try? await taskSleep($0) }
    ) async {
        var wait = initialDelay
        while !Task.isCancelled {
            await sleep(wait)
            wait = interval
            guard !Task.isCancelled else { return }
            switch bootSecurityHoldUpdateStep(await check()) {
            case .keepHolding:
                holdUpdateLogger.info("Boot-security hold: no newer release to install; Darkbloom serving stays off")
            case .restartForRelease(let version):
                holdUpdateLogger.notice(
                    "Boot-security hold: v\(version, privacy: .public) is available; restarting the service to install it")
                do {
                    try restart()
                    return
                } catch {
                    holdUpdateLogger.error(
                        "Boot-security hold: the restart for v\(version, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }
}
