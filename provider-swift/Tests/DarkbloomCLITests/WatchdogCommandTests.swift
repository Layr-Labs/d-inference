import ArgumentParser
import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// Unit tests for the `darkbloom watchdog` subcommand wiring + its cheap config
/// read. The launchctl side effects are environment-dependent (manual /
/// integration verification); here we pin the deterministic pieces.
@Suite("Watchdog command")
struct WatchdogCommandTests {

    @Test("watchdog is registered and parses to a Watchdog command")
    func watchdogParses() throws {
        let command = try Darkbloom.parseAsRoot(["watchdog"])
        #expect(command is Watchdog)
    }

    // MARK: - autoRestartEnabled (cheap config read, fail-open)

    private func writeTempConfig(_ toml: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watchdog-cfg-\(UUID().uuidString).toml")
        try toml.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test("auto_restart = false disables recovery")
    func honoursDisable() throws {
        let url = try writeTempConfig("""
        [provider]
        name = "x"
        auto_restart = false
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(Watchdog.autoRestartEnabled(configPath: url.path) == false)
    }

    @Test("absent auto_restart defaults to enabled")
    func defaultsEnabled() throws {
        let url = try writeTempConfig("""
        [provider]
        name = "x"
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(Watchdog.autoRestartEnabled(configPath: url.path) == true)
    }

    @Test("a missing config file fails open to enabled")
    func failsOpen() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("watchdog-missing-\(UUID().uuidString).toml")
        #expect(Watchdog.autoRestartEnabled(configPath: missing.path) == true)
        #expect(Watchdog.settings(configPath: missing.path, environment: [:]).autoUpdate == true)
    }

    @Test("auto_update = false disables watchdog-owned update checks")
    func honoursAutoUpdateDisable() throws {
        let url = try writeTempConfig("""
        [provider]
        name = "x"
        auto_update = false
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = Watchdog.settings(configPath: url.path, environment: [:])
        #expect(settings.autoRestart)
        #expect(!settings.autoUpdate)
    }

    @Test("DARKBLOOM_NO_UPDATE_CHECK disables only watchdog updates")
    func environmentUpdateOptOut() throws {
        let url = try writeTempConfig("""
        [provider]
        name = "x"
        auto_update = true
        auto_restart = true
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = Watchdog.settings(
            configPath: url.path,
            environment: ["DARKBLOOM_NO_UPDATE_CHECK": "1"]
        )
        #expect(settings.autoRestart)
        #expect(!settings.autoUpdate)
    }

    @Test("raised startup_preload_timeout_secs raises the candidate timeout")
    func derivesCandidateTimeoutFromPreloadConfig() throws {
        let url = try writeTempConfig("""
        [provider]
        name = "x"

        [backend]
        startup_preload_timeout_secs = 420
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = Watchdog.settings(configPath: url.path, environment: [:])
        #expect(settings.candidateStartupTimeoutSeconds == 600)

        let defaults = try writeTempConfig("""
        [provider]
        name = "x"
        """)
        defer { try? FileManager.default.removeItem(at: defaults) }
        #expect(Watchdog.settings(
            configPath: defaults.path, environment: [:]
        ).candidateStartupTimeoutSeconds == 300)
    }

    @Test("tick budget exceeds the bounded network whole-transfer timeout")
    func tickBudgetCoversBoundedDownload() {
        #expect(
            Watchdog.tickDeadlineSeconds
                > SelfUpdater.watchdogResourceTimeoutSeconds
        )
    }

    @Test("restart accepts --config for the watchdog re-arm")
    func restartParsesConfig() throws {
        let command = try Darkbloom.parseAsRoot([
            "restart",
            "--config",
            "/tmp/custom.toml",
        ])
        guard let restart = command as? Restart else {
            Issue.record("expected Restart command")
            return
        }
        #expect(restart.configOptions.config == "/tmp/custom.toml")
    }

    @Test("manual quarantine override is explicit and parseable")
    func manualOverrideParses() throws {
        let command = try Darkbloom.parseAsRoot([
            "update",
            "--override-quarantine",
        ])
        guard let update = command as? Update else {
            Issue.record("expected Update command")
            return
        }
        #expect(update.overrideQuarantine)
    }
}

/// The outcome→persistence mapping: `.restart` is the ONLY decision whose
/// state write stamps `lastRestartAt` (WatchdogPolicy.nextState), and the
/// crash-loop chain measures daemon uptime as `downSince − lastRestartAt` —
/// so ONLY an outcome that actually kickstarted something may map to it. A
/// `.noLongerLoaded` that mapped to `.restart` would stamp a restart that
/// never happened, and a later unrelated crash would read as continuing an
/// old chain.
@Suite("Watchdog tick outage evidence")
struct WatchdogTickOutageTests {

    @Test("a tick reads provider-run.json and liveness: only a dead loaded job whose run is still marked running gets the short grace")
    func tickReadsRunMarkerAndLiveness() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("watchdog-run-marker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = ProviderRunMarker(directory: dir)
        let now: Double = 1_000_000
        let downSince = now - Double(WatchdogAgent.checkIntervalSeconds)
        let state = WatchdogState(downSince: downSince)
        let exited = WatchdogProbe.ProviderLiveness(loaded: true, running: false)
        func tick(_ liveness: WatchdogProbe.ProviderLiveness) -> (evidence: WatchdogDownEvidence, graceSeconds: Double) {
            Watchdog.outageGrace(
                liveness: liveness, providerLoaded: liveness.loaded, runMarker: marker,
                state: state, downSince: downSince, now: now)
        }

        // No marker file: no proof of an unclean exit.
        #expect(tick(exited).evidence == .unconfirmed)
        #expect(tick(exited).graceSeconds == WatchdogPolicy.defaultGraceSeconds)

        // The serve run marked itself running and the process is gone: confirmed, short grace.
        try marker.markRunning(processStartMicros: 42, version: "0.0.0-test", previousExit: nil)
        #expect(tick(exited).evidence == .confirmedUncleanExit)
        #expect(tick(exited).graceSeconds == WatchdogPolicy.confirmedExitGraceSeconds)

        // The same marker with a live process (a hang): the full window.
        let hung = tick(WatchdogProbe.ProviderLiveness(loaded: true, running: true))
        #expect(hung.evidence == .unconfirmed)
        #expect(hung.graceSeconds == WatchdogPolicy.defaultGraceSeconds)

        // The run recorded a clean stop: the full window.
        try marker.markClean(processStartMicros: 42, cause: .update)
        #expect(tick(exited).evidence == .unconfirmed)
        #expect(tick(exited).graceSeconds == WatchdogPolicy.defaultGraceSeconds)
    }
}

@Suite("Watchdog recovery-outcome persistence mapping")
struct WatchdogRecordRecoveryOutcomeTests {

    @Test("only .restartIssued maps to .restart (the lastRestartAt-stamping decision)")
    func onlyIssuedRestartStamps() {
        #expect(Watchdog.recordRecoveryOutcome(
            .restartIssued(updatedTo: nil, rolledBackTo: nil), grace: 300, now: 1_000)
            == .restart)
        #expect(Watchdog.recordRecoveryOutcome(
            .restartIssued(updatedTo: "2.0.0", rolledBackTo: nil), grace: 300, now: 1_000)
            == .restart)
    }

    @Test(".noLongerLoaded restarted nothing — it must not stamp lastRestartAt")
    func noLongerLoadedDoesNotStamp() {
        let decision = Watchdog.recordRecoveryOutcome(
            .noLongerLoaded, grace: 300, now: 1_000)
        // The unloaded-job shape: clears the outage window, stamps nothing.
        #expect(decision == .notManaged)

        // And the policy agrees end to end: persisting that decision leaves
        // lastRestartAt and the chain counter untouched.
        let before = WatchdogState(
            downSince: 700, lastRestartAt: 500, consecutiveCrashLoopRestarts: 2)
        let after = WatchdogPolicy.nextState(for: decision, current: before, now: 1_000)
        #expect(after == WatchdogState(
            downSince: nil, lastRestartAt: 500, consecutiveCrashLoopRestarts: 2))
    }

    @Test("deferred outcomes persist no restart stamp either")
    func deferredOutcomesDoNotStamp() {
        for outcome in [
            WatchdogRecoveryService.DownOutcome.retryBackoff(until: 2_000, reason: "backoff"),
            .lockBusy("busy"),
            .failed("boom"),
        ] {
            let decision = Watchdog.recordRecoveryOutcome(outcome, grace: 300, now: 1_000)
            guard case .waiting = decision else {
                Issue.record("outcome \(outcome) mapped to \(decision), want .waiting")
                continue
            }
            // .waiting persists nothing at all.
            #expect(WatchdogPolicy.nextState(
                for: decision,
                current: WatchdogState(downSince: 700, lastRestartAt: 500),
                now: 1_000) == nil)
        }
    }
}
