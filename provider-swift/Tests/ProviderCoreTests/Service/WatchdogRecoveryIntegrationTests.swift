import Foundation
import Testing
@testable import ProviderCore

@Suite("Watchdog update and rollback integration", .serialized, .timeLimit(.minutes(2)))
struct WatchdogRecoveryIntegrationTests {
    @Test("down provider installs signed release before restart")
    func forwardUpdateWhileDown() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }

        let restarts = RecoveryRestartCounter()
        let service = makeService(
            updater: fixture.updater(baseURL: baseURL),
            restarts: restarts
        )
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )

        #expect(outcome == .restartIssued(updatedTo: "2.0.0", rolledBackTo: nil))
        #expect(restarts.value == 1)
        #expect(try fixture.liveBinaryContents() == "2.0.0-darkbloom")
        #expect(try fixture.persistentStateIsIntact())

        let state = try recoveryStore(fixture).loadState()
        #expect(state.candidate?.release.version == "2.0.0")
        #expect(state.candidate?.failureCount == 0)
        #expect(state.candidate?.pendingAttemptID != nil)
        #expect(state.predecessor?.release.version == "1.0.0")
        #expect(state.predecessor?.release.binaryHash.isEmpty == false)
        #expect(state.predecessor?.release.installedBundleHash.isEmpty == false)
        #expect(state.predecessor?.release.metallibHash.isEmpty == false)
    }

    @Test("third failed start restores predecessor and quarantines candidate")
    func threeFailureRollback() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let first = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 200
        )
        let second = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 300
        )
        let third = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 400
        )

        #expect(first == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(second == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(third == .restartIssued(updatedTo: nil, rolledBackTo: "1.0.0"))
        #expect(try context.fixture.liveBinaryContents() == "1.0.0-darkbloom")
        #expect(try context.fixture.persistentStateIsIntact())

        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil)
        #expect(state.current?.version == "1.0.0")
        #expect(state.quarantine?.version == "2.0.0")
        #expect(state.quarantine?.failureCount == 3)
        #expect(state.predecessor?.release.version == "1.0.0")
    }

    @Test("fresh matching heartbeat promotes after stabilization")
    func successfulStartReset() async throws {
        let context = try await installedCandidate(stabilizationSeconds: 60)
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let firstHeartbeat = DaemonState(
            pid: Self.replacedProcess.pid,
            processIdentity: Self.replacedProcess,
            version: "2.0.0",
            writtenAt: 200,
            startedAt: 150
        )
        let first = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: firstHeartbeat,
            now: 200
        )
        let secondHeartbeat = DaemonState(
            pid: Self.replacedProcess.pid,
            processIdentity: Self.replacedProcess,
            version: "2.0.0",
            writtenAt: 261,
            startedAt: 150
        )
        let second = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: secondHeartbeat,
            now: 261
        )

        #expect(first == .stabilizing(since: 200))
        #expect(second == .promoted(version: "2.0.0"))
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil)
        #expect(state.current?.version == "2.0.0")
        #expect(state.predecessor?.release.version == "1.0.0")
    }

    @Test func frozenFutureAndReusedProcessHeartbeatsCannotPromote() async throws {
        let context = try await installedCandidate(stabilizationSeconds: 60)
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let process = Self.replacedProcess
        var heartbeat = DaemonState(pid: process.pid, processIdentity: process, version: "2.0.0",
                                    writtenAt: 200, startedAt: 100)
        let watchdog = context.service
        #expect(watchdog.observeHealthyProvider(providerRunning: true, daemonState: heartbeat, now: 200)
            == .stabilizing(since: 200))
        #expect(watchdog.observeHealthyProvider(providerRunning: true, daemonState: heartbeat, now: 261)
            == .stabilizing(since: 200))
        heartbeat.writtenAt = 500
        #expect(watchdog.observeHealthyProvider(providerRunning: true, daemonState: heartbeat, now: 262)
            == .stabilizing(since: nil))
        heartbeat.writtenAt = 263
        let reusedPID = ProcessIdentity(pid: process.pid, startTimeMicros: 250_000_000)
        let mismatched = makeService(updater: context.updater, restarts: context.restarts, stabilizationSeconds: 0,
                                     readProcessIdentity: { _ in reusedPID })
        #expect(mismatched.observeHealthyProvider(providerRunning: true, daemonState: heartbeat, now: 263)
            == .stabilizing(since: nil))
        #expect(watchdog.observeHealthyProvider(providerRunning: true, daemonState: heartbeat, now: 263)
            == .stabilizing(since: 263))
        heartbeat.writtenAt = 324
        #expect(watchdog.observeHealthyProvider(providerRunning: true, daemonState: heartbeat, now: 324)
            == .promoted(version: "2.0.0"))
    }

    @Test("installed candidate retries restart without reinstalling")
    func installedCandidateRestartOnly() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        guard case .restartRequired(let current, let installed)
                = await context.updater.checkForUpdate()
        else {
            Issue.record("expected installed candidate restart requirement")
            return
        }
        #expect(current == "1.0.0")
        #expect(installed == "2.0.0")

        let predecessorBefore = try recoveryStore(context.fixture)
            .loadState().predecessor
        let outcome = await context.service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 200
        )
        #expect(outcome == .restartIssued(updatedTo: "2.0.0", rolledBackTo: nil))
        #expect(try fixturePredecessorCount(context.fixture) == 1)
        #expect(try recoveryStore(context.fixture).loadState().predecessor == predecessorBefore)
    }

    @Test("raised preload timeout raises the hung-candidate threshold — no false failure")
    func raisedPreloadTimeoutAvoidsFalseFailure() async throws {
        // Operator raised startup_preload_timeout_secs to 420s; the derived
        // hung-candidate threshold must exceed it (420 + 180 = 600).
        let derived = WatchdogRecoveryService.candidateStartupTimeout(
            preloadTimeoutSecs: 420
        )
        #expect(derived == 600)
        #expect(WatchdogRecoveryService.candidateStartupTimeout(
            preloadTimeoutSecs: 60
        ) == 300)

        let context = try await installedCandidate(
            candidateStartupTimeoutSeconds: derived
        )
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        // 400s into a legitimate 420s preload: process alive, heartbeat not
        // yet written. The fixed 300s threshold would flag this healthy-but-
        // slow candidate as hung and charge a false start failure.
        let health = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: nil,
            now: 100 + 400
        )
        #expect(health == .stabilizing(since: nil))

        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate?.failureCount == 0)
    }

    @Test("alive candidate within startup window defers the down-grace restart path — no false failure")
    func slowPreloadCandidateDefersRestartPath() async throws {
        // preload=420s → candidate startup window = max(300, 420+180) = 600s.
        // installedCandidate arms attemptStartedAt=100 via the install at now=100.
        let window = WatchdogRecoveryService.candidateStartupTimeout(
            preloadTimeoutSecs: 420
        )
        let context = try await installedCandidate(
            candidateStartupTimeoutSeconds: window
        )
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let restartsBefore = context.restarts.value  // 1 from the install

        // now=550: well past the 300s generic down-grace, but within the 600s
        // candidate window; the process is still ALIVE (legitimately preloading).
        // The pre-fix down-grace path charged a failed start here and restarted.
        let outcome = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            providerProcessAlive: true,
            now: 550
        )
        guard case .retryBackoff(let until, let reason) = outcome else {
            Issue.record("expected startup-window backoff, got \(outcome)")
            return
        }
        // attemptStartedAt(100 + real ms elapsed inside the install call)
        // + window(600). The stamp intentionally includes real elapsed time
        // (slow-download fix), so allow the sub-second test-run epsilon.
        #expect(until >= 700 && until < 701)
        #expect(reason.contains("startup window"))
        #expect(context.restarts.value == restartsBefore)  // no restart issued

        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate?.failureCount == 0)         // no failed start charged
        #expect(state.candidate?.pendingAttemptID != nil)   // attempt still pending
        #expect(state.quarantine == nil)                    // no quarantine
        #expect(try context.fixture.liveBinaryContents() == "2.0.0-darkbloom")  // no rollback

        // Contrast: a DEAD candidate at the same instant IS charged a failed
        // start — proving the defer is gated on the process being alive.
        let dead = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            providerProcessAlive: false,
            now: 560
        )
        #expect(dead == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(try recoveryStore(context.fixture)
            .loadState().candidate?.failureCount == 1)
    }

    @Test("exhausted tick budget skips the update at a safe point but still restarts")
    func tickDeadlineSkipsUpdateSafely() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }

        let restarts = RecoveryRestartCounter()
        let service = makeService(
            updater: fixture.updater(baseURL: baseURL),
            restarts: restarts,
            isPastTickDeadline: { true }
        )
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )

        // The newer release was available but the exhausted budget defers it;
        // the restart action still fires and the live install is untouched.
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
        let state = try recoveryStore(fixture).loadState()
        #expect(state.candidate == nil)
    }

    @Test("a release check that gets no answer still restarts the current install")
    func failedCheckStillRestarts() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let restarts = RecoveryRestartCounter()
        let lines = WatchdogLogLines()
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: updater, restarts: restarts, log: { lines.append($0) })

        let outcome = await service.recoverDownProvider(autoUpdateEnabled: true, now: 100)

        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
        #expect(lines.all.contains { $0.hasPrefix("update check failed; restarting current install: couldn't reach 127.0.0.1:1 (3 tries): ") },
                "\(lines.all)")
    }

    @Test("enrolled candidate promotes through persisted state with current and pre-update readers", arguments: [false, true])
    func enrolledCandidatePromotes(legacyReader: Bool) async throws {
        let context = try await installedCandidate(stabilizationSeconds: 60)
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("enrolled-watchdog-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        func heartbeat(now: Double) throws -> DaemonState {
            var snapshot = ModelAutopilotSnapshot(enabled: true,
                residentModels: [.init(modelId: "test", residentSeconds: 90, idleSeconds: 60, weightsGb: 1)])
            snapshot.observeOnly = true
            snapshot.loadHistory = [.init(modelId: "test", loadMs: 200, measuredAtMs: 1000)]
            DaemonStateFile.write(DaemonState(pid: Self.replacedProcess.pid, processIdentity: Self.replacedProcess,
                version: "2.0.0", writtenAt: now,
                startedAt: 150, autopilot: snapshot, autopilotPhase: "shadow"), to: url)
            if legacyReader {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                return try decoder.decode(LegacyAutopilotDaemonState.self, from: Data(contentsOf: url)).heartbeat()
            }
            return try #require(DaemonStateFile.read(from: url))
        }
        #expect(context.service.observeHealthyProvider(providerRunning: true,
            daemonState: try heartbeat(now: 200), now: 200) == .stabilizing(since: 200))
        #expect(context.service.observeHealthyProvider(providerRunning: true,
            daemonState: try heartbeat(now: 261), now: 261) == .promoted(version: "2.0.0"))
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil)
        #expect(state.quarantine == nil)
        #expect(state.current?.version == "2.0.0")
    }

    @Test("watchdog network session is bounded")
    func watchdogSessionIsBounded() {
        let session = SelfUpdater.watchdogURLSession()
        #expect(
            session.configuration.timeoutIntervalForRequest
                == SelfUpdater.watchdogRequestTimeoutSeconds
        )
        #expect(
            session.configuration.timeoutIntervalForResource
                == SelfUpdater.watchdogResourceTimeoutSeconds
        )
        #expect(!session.configuration.waitsForConnectivity)
    }

    @Test("new version without heartbeat is a failed start, even if process lives")
    func hungCandidateCountsAsFailedStart() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let health = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: nil,
            now: 401
        )
        // The launch stamp includes the real ms elapsed inside the install
        // call (slow-download fix), so range-check rather than exact-match.
        guard case .inactiveCandidate(let launchedAt) = health else {
            Issue.record("expected inactive candidate, got \(health)")
            return
        }
        #expect(launchedAt >= 100 && launchedAt < 101)

        let recovery = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 401
        )
        #expect(recovery == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(try recoveryStore(context.fixture)
            .loadState().candidate?.failureCount == 1)
    }

    /// Only me's background service after an update: its preload waits for every model it serves, with no time limit,
    /// and its server writes the daemon state from before that preload, refreshed every 250 ms
    /// (`StandaloneServer.startLifecycleControl`, which `Start.startOnlyMeServer` starts first). At every watchdog tick
    /// of a 10-minute first load the new release has a fresh heartbeat: it is promoted, and never charged a failed
    /// start, killed or rolled back. Without the heartbeat the same load is a failed start at 5 minutes
    /// (`hungCandidateCountsAsFailedStart`), and three are a rollback (`threeFailureRollback`).
    @Test("a 10-minute Only me preload after an update, with its heartbeat: promoted, never killed or rolled back")
    func onlyMeLongPreloadAfterAnUpdate() async throws {
        // The new release launched at 100 s; its startup window is 5 minutes.
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let restartsBefore = context.restarts.value

        var outcomes: [WatchdogRecoveryService.HealthOutcome] = []
        for now in stride(from: 160.0, through: 760, by: 60) {
            // Only me's state as its server writes it while the preload runs: this release, a quarter second old.
            let heartbeat = DaemonState(pid: 4242, processIdentity: ProcessIdentity(pid: 4242, startTimeMicros: 100_000_000),
                                        version: "2.0.0", writtenAt: now - 0.25, startedAt: 100,
                                        inferenceActive: false, lifecycle: ProviderDrainStatus())
            outcomes.append(context.service.observeHealthyProvider(providerRunning: true, daemonState: heartbeat,
                                                                   now: now))
        }
        #expect(!outcomes.contains { if case .inactiveCandidate = $0 { true } else { false } }, "\(outcomes)")
        #expect(outcomes.contains(.promoted(version: "2.0.0")), "\(outcomes)")
        #expect(context.restarts.value == restartsBefore, "never killed")
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.current?.version == "2.0.0" && state.quarantine == nil, "never rolled back")
        #expect(try context.fixture.liveBinaryContents() == "2.0.0-darkbloom")
    }

    // MARK: - A restart the owner asks for

    /// The update's process (pid 4242) served the new release from 100 s; at 520 s the owner's `darkbloom restart`
    /// (or `stop` and then `start`) replaced it with pid 4343.
    private static let replacedProcess = ProcessIdentity(pid: 4242, startTimeMicros: 100_000_000)
    private static let restartedProcess = ProcessIdentity(pid: 4343, startTimeMicros: 520_000_000)

    /// `provider-run.json` once the replaced process ended: a clean stop it recorded with `stop` as the cause, or none
    /// (nil): a crash, a hang, a SIGKILL or a power loss leaves its record `running`. The replaced process's record
    /// until the restarted process records its start (`ProviderProcessRun.begin`), then the restarted process's
    /// (`recordedByTheNewProcess`), which keeps how the replaced one ended.
    private static func runMarker(replacedEnded stop: ProviderRunMarker.ExitCause?,
                                  recordedByTheNewProcess: Bool) -> ProviderRunMarker.Record {
        if recordedByTheNewProcess {
            return .init(state: .running, processStartMicros: restartedProcess.startTimeMicros, version: "2.0.0",
                         previousExit: stop == nil ? .unclean : .clean, previousExitCause: stop)
        }
        return .init(state: stop == nil ? .running : .clean, processStartMicros: replacedProcess.startTimeMicros,
                     version: "2.0.0", exitCause: stop, exitedAt: stop == nil ? nil : 519.5, previousExit: .clean)
    }

    /// The watchdog after that restart: launchd runs pid 4343 (none once `crashed`), and only that pid lives.
    private func watchdogAfterRestart(
        _ context: InstalledContext, crashed: Bool = false, candidateStartupTimeoutSeconds: Double = 300,
        runMarker: ProviderRunMarker.Record = Self.runMarker(replacedEnded: .lifecycleCommand,
                                                             recordedByTheNewProcess: false)
    ) -> WatchdogRecoveryService {
        let restarted = Self.restartedProcess
        return makeService(updater: context.updater, restarts: context.restarts,
                           candidateStartupTimeoutSeconds: candidateStartupTimeoutSeconds,
                           launchSnapshot: { ProviderLaunchSnapshot(label: "io.darkbloom.provider", runs: 2,
                                                                    process: crashed ? nil : restarted) },
                           processAlive: { !crashed && $0 == restarted.pid },
                           runMarker: { runMarker })
    }

    /// The daemon state the replaced process left: the re-armed watchdog's first check reads it.
    private static let replacedProcessState = DaemonState(pid: replacedProcess.pid, processIdentity: replacedProcess,
                                                          version: "2.0.0", writtenAt: 519, startedAt: 100)

    /// One watchdog tick while launchd runs the provider, as `Watchdog.runTick` takes it: the health observation, then
    /// the failed-start path when that finds the candidate inactive.
    private func healthyTick(_ watchdog: WatchdogRecoveryService, daemonState: DaemonState?, now: Double) async
        -> WatchdogRecoveryService.HealthOutcome {
        let health = watchdog.observeHealthyProvider(providerRunning: true, daemonState: daemonState, now: now)
        if case .inactiveCandidate = health {
            _ = await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: true, now: now)
        }
        return health
    }

    private func setFailedStarts(_ count: Int, _ context: InstalledContext) throws {
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.candidate?.failureCount = count
        try store.writeState(state)
    }

    /// `darkbloom restart` 7 minutes after an update, before the release is promoted: the command stops the watchdog,
    /// replaces the provider and starts the watchdog again, whose first check runs at once and still reads the daemon
    /// state of the process it replaced. Timed from the update's launch, that was a start without a heartbeat: a failed
    /// start, and with two before it a rollback that quarantined a release nothing was wrong with (0.10.11). The
    /// replaced process recorded its stop on request (`lifecycle_command`; an update's or a stalled App Attest call's
    /// own relaunch records `update` or `stall_restart`), before or after the new process replaced its record: the new
    /// process's window runs from its own start.
    @Test("a restart the owner or the provider asks for before promotion is not a failed start, with two before it",
          arguments: [ProviderRunMarker.ExitCause.lifecycleCommand, .update, .stallRestart], [false, true])
    func requestedRestartIsNotAFailedStart(stop: ProviderRunMarker.ExitCause,
                                           recordedByTheNewProcess: Bool) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        try setFailedStarts(2, context)
        let restartsBefore = context.restarts.value
        let watchdog = watchdogAfterRestart(
            context, runMarker: Self.runMarker(replacedEnded: stop, recordedByTheNewProcess: recordedByTheNewProcess))

        #expect(await healthyTick(watchdog, daemonState: Self.replacedProcessState, now: 521) == .stabilizing(since: nil))
        var outcomes: [WatchdogRecoveryService.HealthOutcome] = []
        for now in stride(from: 560.0, through: 760, by: 60) {
            let heartbeat = DaemonState(pid: Self.restartedProcess.pid, processIdentity: Self.restartedProcess,
                                        version: "2.0.0", writtenAt: now - 1, startedAt: 520)
            outcomes.append(await healthyTick(watchdog, daemonState: heartbeat, now: now))
        }
        #expect(outcomes == [.stabilizing(since: 560), .stabilizing(since: 560), .stabilizing(since: 560),
                             .promoted(version: "2.0.0")], "promoted 180 s after the new process's first heartbeat")
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil && state.current?.version == "2.0.0" && state.quarantine == nil)
        #expect(context.restarts.value == restartsBefore, "the restarted provider was never killed")
        #expect(try context.fixture.liveBinaryContents() == "2.0.0-darkbloom")
    }

    /// The protection stays: a restarted process that sends no heartbeat of the new release within its startup window is
    /// a failed start, timed from its own start as the update's launch is.
    @Test("a restarted candidate that never sends its first heartbeat is a failed start, timed from its own start")
    func requestedRestartWithoutAHeartbeatIsAFailedStart() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let watchdog = watchdogAfterRestart(
            context, runMarker: Self.runMarker(replacedEnded: .lifecycleCommand, recordedByTheNewProcess: true))

        for now in [521.0, 580, 700, 819] {
            #expect(watchdog.observeHealthyProvider(providerRunning: true, daemonState: Self.replacedProcessState, now: now)
                == .stabilizing(since: nil), "inside the restarted process's own 300 s at \(now)")
        }
        #expect(try recoveryStore(context.fixture).loadState().candidate?.failureCount == 0)
        let health = watchdog.observeHealthyProvider(providerRunning: true, daemonState: Self.replacedProcessState, now: 821)
        #expect(health == .inactiveCandidate(launchedAt: 520), "timed from the restarted process's start")
        guard case .inactiveCandidate = health else { return }
        let outcome = await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: true, now: 821)
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(try recoveryStore(context.fixture).loadState().candidate?.failureCount == 1)
    }

    /// The down path's startup grace for a live candidate (a long preload) is timed from that process's start too.
    @Test("a live restarted candidate inside its own startup window defers the down path — no failed start")
    func requestedRestartDefersTheDownPathInsideItsOwnWindow() async throws {
        // startup_preload_timeout_secs = 420: the window is 600 s.
        let window = WatchdogRecoveryService.candidateStartupTimeout(preloadTimeoutSecs: 420)
        let context = try await installedCandidate(candidateStartupTimeoutSeconds: window)
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let restartsBefore = context.restarts.value
        let watchdog = watchdogAfterRestart(context, candidateStartupTimeoutSeconds: window)

        let outcome = await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: true, now: 900)
        #expect(outcome == .retryBackoff(until: 1_120, reason: "candidate still within startup window"))
        #expect(try recoveryStore(context.fixture).loadState().candidate?.failureCount == 0)
        #expect(context.restarts.value == restartsBefore)
    }

    /// A crash is still a failed start after a restart the owner asked for, and the third one rolls the release back.
    @Test("a crash after a restart the owner asked for is still a failed start; the third rolls the release back")
    func crashAfterARequestedRestartStillCounts() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        try setFailedStarts(2, context)
        let watchdog = watchdogAfterRestart(context, crashed: true)

        let outcome = await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: false, now: 900)
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: "1.0.0"))
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil && state.current?.version == "1.0.0")
        #expect(state.quarantine?.version == "2.0.0" && state.quarantine?.failureCount == 3)
        #expect(try context.fixture.liveBinaryContents() == "1.0.0-darkbloom")
    }

    // MARK: - A restart nobody asked for

    /// The new release crashes 40 s into every start, and something outside the watchdog (a script, a login item)
    /// starts the provider again 20 s later, inside the watchdog's 5-minute down grace: the watchdog never sees it
    /// down, only a newer process and no heartbeat of the new release. A newer process is no sign that the one it
    /// replaced stopped cleanly: each crash is a failed start, timed from the attempt, and the third rolls the release
    /// back.
    @Test("a release that crashes, started again from outside the watchdog each time, rolls back at its third crash")
    func crashLoopRestartedFromOutsideStillRollsBack() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let launched = LaunchedProviderProcess()
        let watchdog = makeService(updater: context.updater, restarts: context.restarts,
                                   launchSnapshot: { launched.snapshot }, processAlive: { launched.isAlive($0) })

        var attempt = 100.0
        var outcomes: [WatchdogRecoveryService.DownOutcome] = []
        for round in 0..<3 {
            let crashed = DaemonState(pid: Int32(4300 + round), version: "2.0.0", writtenAt: attempt + 30,
                                      startedAt: attempt)
            let restartedFromOutside = UInt64((attempt + 60) * 1_000_000)
            launched.start(ProcessIdentity(pid: Int32(4400 + round), startTimeMicros: restartedFromOutside))
            let now = attempt + 302
            let health = watchdog.observeHealthyProvider(providerRunning: true, daemonState: crashed, now: now)
            guard case .inactiveCandidate = health else {
                Issue.record("crash \(round + 1): expected a failed start, got \(health)")
                return
            }
            outcomes.append(await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: true,
                                                               now: now))
            // The watchdog's restart is the next attempt.
            attempt = now
        }
        #expect(outcomes == [.restartIssued(updatedTo: nil, rolledBackTo: nil),
                             .restartIssued(updatedTo: nil, rolledBackTo: nil),
                             .restartIssued(updatedTo: nil, rolledBackTo: "1.0.0")])
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil && state.current?.version == "1.0.0")
        #expect(state.quarantine?.version == "2.0.0" && state.quarantine?.failureCount == 3)
        #expect(try context.fixture.liveBinaryContents() == "1.0.0-darkbloom")
    }

    /// The new release hangs the Mac at 200 s: its provider stops heartbeating, and the owner holds the power button
    /// (or the kernel panics). At login launchd starts the provider again (pid 4545, 420 s), and the watchdog's first
    /// check reads the hung process's last daemon state. Nothing recorded a clean stop: the hang is a failed start,
    /// timed from the update's launch, as on dev.
    @Test("a reboot after the new release hung the Mac is a failed start, timed from the update's launch")
    func rebootAfterAHangIsAFailedStart() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let restartsBefore = context.restarts.value
        let launched = LaunchedProviderProcess()
        launched.start(ProcessIdentity(pid: 4545, startTimeMicros: 420_000_000))
        let watchdog = makeService(updater: context.updater, restarts: context.restarts,
                                   launchSnapshot: { launched.snapshot }, processAlive: { launched.isAlive($0) })
        let hung = DaemonState(pid: Self.replacedProcess.pid, processIdentity: Self.replacedProcess, version: "2.0.0",
                               writtenAt: 199, startedAt: 100)

        let health = watchdog.observeHealthyProvider(providerRunning: true, daemonState: hung, now: 421)
        guard case .inactiveCandidate(let launchedAt) = health else {
            Issue.record("expected a failed start, got \(health)")
            return
        }
        #expect(launchedAt >= 100 && launchedAt < 101, "timed from the update's launch, not from the reboot")
        let outcome = await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: true, now: 421)
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(try recoveryStore(context.fixture).loadState().candidate?.failureCount == 1)
        #expect(context.restarts.value == restartsBefore + 1)
    }

    /// 7 minutes after an update the provider ends with no stop on request: a crash, a SIGKILL or a hang leaves its
    /// record `running`, and a SIGTERM from outside the CLI (a logout, a reboot, a script's `kill`, a `launchctl
    /// kickstart -k`) records `shutdown`. Something starts pid 4343 at 520 s (a script, the login, the owner), and the
    /// watchdog's first check reads the ended process's daemon state. The window stays the attempt's, before or after
    /// the new process replaced the record: a failed start, and with two before it a rollback.
    @Test("a newer process after a stop nobody asked for has no window of its own: a failed start; the third rolls back",
          arguments: [ProviderRunMarker.ExitCause?.none, .shutdown], [false, true])
    func stopNobodyAskedForIsAFailedStart(stop: ProviderRunMarker.ExitCause?,
                                          recordedByTheNewProcess: Bool) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        try setFailedStarts(2, context)
        let watchdog = watchdogAfterRestart(
            context, runMarker: Self.runMarker(replacedEnded: stop, recordedByTheNewProcess: recordedByTheNewProcess))

        let health = watchdog.observeHealthyProvider(providerRunning: true, daemonState: Self.replacedProcessState,
                                                     now: 521)
        guard case .inactiveCandidate(let launchedAt) = health else {
            Issue.record("expected a failed start, got \(health)")
            return
        }
        #expect(launchedAt >= 100 && launchedAt < 101, "timed from the update's launch")
        let outcome = await watchdog.recoverDownProvider(autoUpdateEnabled: false, providerProcessAlive: true, now: 521)
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: "1.0.0"))
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.quarantine?.version == "2.0.0" && state.quarantine?.failureCount == 3)
    }

    // MARK: - Restarts that keep a release from promotion

    /// Something outside the watchdog restarts the provider every 122 s (662f2d50: `darkbloom restart` from a script,
    /// CRASH-0915). No restart is a failed start, but a release is promoted only once one process has served it for
    /// the stabilization window, so this one never is, and nothing said why. From the fifth restart the watchdog says
    /// so in `watchdog.log`, once at 5, 10, 20, 40… restarts.
    @Test("an unpromoted release restarted 5 and 10 times: the watchdog warns once each, naming what promotion needs")
    func restartsBeforePromotionAreLogged() async throws {
        let context = try await installedCandidate(stabilizationSeconds: 600)
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let lines = WatchdogLogLines()
        let launched = LaunchedProviderProcess()
        let watchdog = makeService(updater: context.updater, restarts: context.restarts, stabilizationSeconds: 600,
                                   launchSnapshot: { launched.snapshot }, log: { lines.append($0) })

        var outcomes: [WatchdogRecoveryService.HealthOutcome] = []
        var warnings: [Int] = []
        for restart in 0...10 {
            let started = 100 + 122 * Double(restart)
            let process = ProcessIdentity(pid: Int32(4242 + restart), startTimeMicros: UInt64(started * 1_000_000))
            launched.start(process)
            for now in [started + 30, started + 90] {
                let heartbeat = DaemonState(pid: process.pid, processIdentity: process, version: "2.0.0",
                                            writtenAt: now - 1, startedAt: started)
                outcomes.append(watchdog.observeHealthyProvider(providerRunning: true, daemonState: heartbeat,
                                                                now: now))
            }
            warnings.append(lines.all.filter { $0.contains("times before its promotion") }.count)
        }
        #expect(warnings == [0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 2], "\(lines.all)")
        let warned = lines.all.filter { $0.contains("times before its promotion") }
        #expect(warned.first?.contains("v2.0.0 restarted 5 times before its promotion") == true, "\(warned)")
        #expect(warned.first?.contains("600 s") == true, "\(warned)")
        #expect(warned.first?.contains("a script, a cron job or a login item") == true, "\(warned)")
        #expect(warned.last?.contains("v2.0.0 restarted 10 times before its promotion") == true, "\(warned)")
        #expect(outcomes.allSatisfy { if case .stabilizing = $0 { true } else { false } }, "\(outcomes)")
        #expect(try recoveryStore(context.fixture).loadState().candidate?.failureCount == 0)
    }

    @Test("process death after atomic app exchange is recovered")
    func crashBetweenRenameAndMetadata() throws {
        enum InjectedCrash: Error { case afterExchange }

        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        guard case .success(let staged) = updater.stageBundleForTesting(
            from: fixture.tarball,
            release: fixture.release,
            installDir: fixture.installRoot
        ) else {
            Issue.record("failed to stage fixture")
            return
        }

        let crashingStore = UpdateRecoveryStore(
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            faultInjector: { point in
                if point == .liveLayoutReplaced { throw InjectedCrash.afterExchange }
            }
        )
        let firstLock = try UpdateProcessLock.acquire(
            at: crashingStore.lockPath,
            operation: "crashing-commit"
        )
        #expect(throws: InjectedCrash.self) {
            try crashingStore.commit(
                staged: staged,
                currentVersion: fixture.oldVersion,
                now: 100
            )
        }
        firstLock.release()
        #expect(try fixture.liveBinaryContents() == "2.0.0-darkbloom")

        let recoveredStore = recoveryStore(fixture)
        let recoveryLock = try UpdateProcessLock.acquire(
            at: recoveredStore.lockPath,
            operation: "post-crash-recovery"
        )
        defer { recoveryLock.release() }
        try recoveredStore.recoverInterruptedTransaction(now: 101)

        let state = try recoveredStore.loadState()
        #expect(state.candidate?.release.version == "2.0.0")
        #expect(state.predecessor?.release.version == "1.0.0")
        #expect(!FileManager.default.fileExists(
            atPath: recoveredStore.recoveryRoot
                .appendingPathComponent("transaction.json").path
        ))
    }

    @Test("every app transaction boundary is restart-safe")
    func allPowerLossBoundaries() throws {
        enum PowerLoss: Error { case injected }

        for point in UpdateRecoveryStore.FaultPoint.allCases {
            let fixture = try UpdateRecoveryFixture()
            defer { fixture.cleanup() }
            let updater = SelfUpdater(
                coordinatorBaseURL: "http://127.0.0.1:1",
                installRoot: fixture.installRoot,
                verifyCodeSignatures: false,
                currentVersion: fixture.oldVersion,
                releaseCheck: .withoutPauses
            )
            guard case .success(let staged) = updater.stageBundleForTesting(
                from: fixture.tarball,
                release: fixture.release,
                installDir: fixture.installRoot
            ) else {
                Issue.record("failed to stage at \(point)")
                continue
            }
            let store = UpdateRecoveryStore(
                installRoot: fixture.installRoot,
                verifyCodeSignatures: false,
                faultInjector: { hit in
                    if hit == point { throw PowerLoss.injected }
                }
            )
            let lock = try UpdateProcessLock.acquire(
                at: store.lockPath,
                operation: "power-loss-\(point)"
            )
            do {
                try store.commit(
                    staged: staged,
                    currentVersion: fixture.oldVersion,
                    now: 100
                )
                Issue.record("fault \(point) did not interrupt commit")
            } catch PowerLoss.injected {
                // Expected process-death boundary.
            }
            lock.release()

            let recovered = UpdateRecoveryStore(
                installRoot: fixture.installRoot,
                verifyCodeSignatures: false
            )
            let recoveryLock = try UpdateProcessLock.acquire(
                at: recovered.lockPath,
                operation: "power-loss-recovery"
            )
            try recovered.recoverInterruptedTransaction(now: 101)
            recoveryLock.release()

            let expected = point == .predecessorPromoted
                ? "1.0.0-darkbloom"
                : "2.0.0-darkbloom"
            #expect(try fixture.liveBinaryContents() == expected)
            #expect(try fixture.persistentStateIsIntact())
        }
    }

    @Test("corrupt predecessor is refused without touching current install")
    func corruptPredecessorRefused() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let predecessorBinary = context.fixture.installRoot
            .appendingPathComponent(
                "recovery/predecessor/Darkbloom.app/Contents/MacOS/darkbloom")
        try Data("tampered predecessor".utf8).write(to: predecessorBinary)

        _ = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 200
        )
        _ = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 300
        )
        let third = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 400
        )

        guard case .retryBackoff(_, let reason) = third else {
            Issue.record("expected rollback safety backoff, got \(third)")
            return
        }
        #expect(reason.contains("hash mismatch"))
        #expect(try context.fixture.liveBinaryContents() == "2.0.0-darkbloom")
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate?.failureCount == 3)
        #expect(state.candidate?.retryNotBefore == 700)
        #expect(state.quarantine == nil)
    }

    @Test("blocked-rollback candidate retries from the healthy path once its backoff expires")
    func blockedCandidateRetriesFromHealthyPath() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        // Corrupt the rollback material so the third failure REFUSES rollback
        // and parks the candidate in retry backoff (clearing pendingAttemptID).
        let predecessorBinary = context.fixture.installRoot
            .appendingPathComponent(
                "recovery/predecessor/Darkbloom.app/Contents/MacOS/darkbloom")
        try Data("tampered predecessor".utf8).write(to: predecessorBinary)
        _ = await context.service.recoverDownProvider(autoUpdateEnabled: false, now: 200)
        _ = await context.service.recoverDownProvider(autoUpdateEnabled: false, now: 300)
        guard case .retryBackoff = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 400
        ) else {
            Issue.record("expected refused rollback to enter retry backoff")
            return
        }
        let parked = try recoveryStore(context.fixture).loadState()
        #expect(parked.candidate?.pendingAttemptID == nil)
        #expect(parked.candidate?.retryNotBefore == 700)
        #expect(parked.candidate?.rollbackBlockedReason != nil)

        // Hung-but-alive candidate: launchd says running, no heartbeat. While
        // the backoff is active the healthy path must keep waiting…
        let waiting = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: nil,
            now: 650
        )
        #expect(waiting == .stabilizing(since: nil))

        // …but once it expires, the healthy path must bridge back into
        // recovery. Pre-fix this returned .stabilizing forever: with
        // pendingAttemptID cleared, .inactiveCandidate could never fire again
        // and the launchd-running hung candidate kept the down path away —
        // the host stayed wedged indefinitely.
        let health = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: nil,
            now: 701
        )
        guard case .blockedCandidateRetry(let reason) = health else {
            Issue.record("expected blocked-candidate retry bridge, got \(health)")
            return
        }
        #expect(reason.contains("hash mismatch"))

        // The bridged recovery call retries the candidate launch (rollback
        // stays refused, so the still-intact current install is relaunched
        // and the attempt is re-armed for future failure attribution).
        let outcome = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            providerProcessAlive: true,
            now: 701
        )
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate?.pendingAttemptID != nil)
        #expect(state.candidate?.rollbackBlockedReason == nil)
        #expect(try context.fixture.liveBinaryContents() == "2.0.0-darkbloom")
    }

    @Test("unproven launch evidence cannot arm an attempt for a serving predecessor",
          arguments: ["no-baseline-both", "no-baseline-runs", "no-baseline-process", "identity-became-readable"])
    func unprovenLaunchEvidencePreservesIntent(scenario: String) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let predecessor = ProcessIdentity(pid: 4242, startTimeMicros: 50_000_000)
        let baseline: ProviderLaunchSnapshot? = scenario == "identity-became-readable"
            ? ProviderLaunchSnapshot(label: "io.darkbloom.provider", runs: 10, process: nil)
            : nil
        let unchanged = ProviderLaunchSnapshot(
            label: "io.darkbloom.provider",
            runs: scenario == "no-baseline-process" ? nil : 10,
            process: scenario == "no-baseline-runs" ? nil : predecessor)
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        try store.writeState(state)
        // Use the real updater's lease and durable writer. Cancellation of a
        // subsequent restart is represented by making no launch callback.
        try context.updater.prepareCandidateLaunch(
            operation: "test-unproven-launch-evidence", baseline: baseline)
        let intentID = try #require(try store.loadState().candidate?.launchIntent?.id)
        let restartsBefore = context.restarts.value
        let watchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            launchSnapshot: { unchanged })
        var lastHealth: WatchdogRecoveryService.HealthOutcome = .noCandidate
        for now in [200.0, 501.0, 1_000.0] {
            lastHealth = watchdog.observeHealthyProvider(
                providerRunning: true,
                daemonState: DaemonState(
                    pid: predecessor.pid, version: "1.0.0", writtenAt: now, startedAt: 50),
                now: now)
            state = try store.loadState()
            #expect(lastHealth == .stabilizing(since: nil))
        }
        #expect(state.candidate?.launchIntent?.id == intentID)
        #expect(state.candidate?.pendingAttemptID == nil)
        #expect(state.candidate?.attemptStartedAt == nil)
        #expect(state.candidate?.failureCount == 0)
        state = try store.loadState()
        #expect(state.candidate?.failureCount == 0)
        #expect(context.restarts.value == restartsBefore)
        #expect(state.quarantine == nil)
        #expect(try context.fixture.persistentStateIsIntact())
    }

    @Test("prelaunch health observation retains evidence for a later silent launch",
          arguments: [false, true])
    func prelaunchHealthObservationRetainsIntent(processChanged: Bool) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let baseline = ProviderLaunchSnapshot(
            label: "io.darkbloom.provider", runs: 10,
            process: ProcessIdentity(pid: 4242, startTimeMicros: 50_000_000))
        let launched = ProviderLaunchSnapshot(
            label: baseline.label, runs: processChanged ? 10 : 11,
            process: processChanged
                ? ProcessIdentity(pid: 4242, startTimeMicros: 175_000_000) : baseline.process)
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        try store.writeState(state)
        try context.updater.prepareCandidateLaunch(
            operation: "test-prelaunch-health-observation", baseline: baseline)
        let intentID = try #require(try store.loadState().candidate?.launchIntent?.id)
        let prelaunchWatchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            launchSnapshot: { baseline })
        #expect(prelaunchWatchdog.observeHealthyProvider(
            providerRunning: true,
            daemonState: DaemonState(pid: 4242, version: "1.0.0", writtenAt: 150, startedAt: 50),
            now: 150) == .stabilizing(since: nil))
        state = try store.loadState()
        #expect(state.candidate?.launchIntent?.id == intentID)
        #expect(state.candidate?.pendingAttemptID == nil)
        // Recreate the service, forcing recovery to rely on durable evidence.
        let watchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            launchSnapshot: { launched })
        #expect(watchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 200) == .stabilizing(since: nil))
        state = try store.loadState()
        #expect(state.candidate?.pendingAttemptID == intentID)
        #expect(state.candidate?.attemptStartedAt == 200)
        #expect(watchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 499) == .stabilizing(since: nil))
        var lastHealth: WatchdogRecoveryService.HealthOutcome = .noCandidate
        for now in [501.0, 1_000.0] {
            lastHealth = watchdog.observeHealthyProvider(
                providerRunning: true, daemonState: nil, now: now)
            #expect(lastHealth == .inactiveCandidate(launchedAt: 200))
        }
        #expect(try store.loadState().candidate?.failureCount == 0)
        let restartsBefore = context.restarts.value
        if case .inactiveCandidate = lastHealth {
            let result = await watchdog.recoverDownProvider(
                autoUpdateEnabled: false, providerProcessAlive: true, now: 1_000)
            #expect(result == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        }
        state = try store.loadState()
        #expect(state.candidate?.failureCount == 1)
        #expect(context.restarts.value == restartsBefore + 1)
        #expect(watchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 1_001) == .stabilizing(since: nil))
        #expect(try store.loadState().candidate?.failureCount == 1)
        #expect(try context.fixture.persistentStateIsIntact())
    }

    @Test("healthy launch reconciliation requires comparable evidence from the same job",
          arguments: ["runs-only", "identity-only", "decreasing-runs", "missing-current-runs", "missing-saved-runs", "different-job"])
    func partialLaunchEvidenceRequiresComparison(scenario: String) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let predecessor = ProcessIdentity(pid: 4242, startTimeMicros: 50_000_000)
        let baseline = ProviderLaunchSnapshot(
            label: "io.darkbloom.provider",
            runs: ["identity-only", "missing-saved-runs"].contains(scenario) ? nil : 10,
            process: scenario == "runs-only" ? nil : predecessor)
        let current = ProviderLaunchSnapshot(
            label: scenario == "different-job" ? "io.darkbloom.other" : baseline.label,
            runs: ["identity-only", "missing-current-runs"].contains(scenario)
                ? nil : (scenario == "decreasing-runs" ? 9 : 11),
            process: scenario == "runs-only" ? nil
                : (scenario == "identity-only"
                    ? ProcessIdentity(pid: 4242, startTimeMicros: 175_000_000) : predecessor))
        let launchProven = ["runs-only", "identity-only"].contains(scenario)
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        try store.writeState(state)
        try context.updater.prepareCandidateLaunch(
            operation: "test-partial-launch-evidence", baseline: baseline)
        let intentID = try #require(try store.loadState().candidate?.launchIntent?.id)
        let watchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            launchSnapshot: { current })
        #expect(watchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 200) == .stabilizing(since: nil))
        state = try store.loadState()
        #expect(state.candidate?.launchIntent?.id == (launchProven ? nil : intentID))
        #expect(state.candidate?.pendingAttemptID == (launchProven ? intentID : nil))
        #expect(state.candidate?.attemptStartedAt == (launchProven ? 200 : nil))
        #expect(watchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 501)
            == (launchProven ? .inactiveCandidate(launchedAt: 200) : .stabilizing(since: nil)))
        #expect(try store.loadState().candidate?.failureCount == 0)
        #expect(context.restarts.value == 1)
        #expect(try context.fixture.persistentStateIsIntact())
    }

    @Test("interrupted launch receipt is recovered before a silent candidate times out", arguments: [false, true])
    func interruptedLaunchReceiptTimesOut(processChanged: Bool) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let baseline = ProviderLaunchSnapshot(
            label: "io.darkbloom.provider", runs: 10,
            process: ProcessIdentity(pid: 4242, startTimeMicros: 1))
        let launched = ProviderLaunchSnapshot(
            label: baseline.label, runs: processChanged ? 10 : 11,
            process: processChanged
                ? ProcessIdentity(pid: 4242, startTimeMicros: 2) : baseline.process)
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        let prepared = state.prepareLaunchIntent(now: 100, baseline: baseline)
        #expect(prepared)
        let intentID = try #require(state.candidate?.launchIntent?.id)
        try store.writeState(state)

        // A transient launchctl snapshot failure cannot erase the durable
        // evidence needed by a later watchdog tick.
        let missingSnapshot = makeService(
            updater: context.updater, restarts: context.restarts, launchSnapshot: { nil })
        #expect(missingSnapshot.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 150
        ) == .stabilizing(since: nil))
        #expect(try store.loadState().candidate?.launchIntent?.id == intentID)

        // Recreate the service from the durable pre-kickstart intent: the
        // old watchdog died after launchd started the process, before it
        // could persist markLaunchIssued. No heartbeat has arrived yet.
        let restartedWatchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            launchSnapshot: { launched })
        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 200
        ) == .stabilizing(since: nil))
        state = try store.loadState()
        #expect(state.candidate?.pendingAttemptID == intentID)
        #expect(state.candidate?.launchIntent == nil)
        #expect(state.candidate?.attemptStartedAt == 200)
        #expect(state.candidate?.failureCount == 0)

        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 499
        ) == .stabilizing(since: nil))
        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 501
        ) == .inactiveCandidate(launchedAt: 200))
        #expect(try store.loadState().candidate?.attemptStartedAt == 200)

        let restartsBefore = context.restarts.value
        let recovery = await restartedWatchdog.recoverDownProvider(
            autoUpdateEnabled: false, providerProcessAlive: true, now: 501)
        #expect(recovery == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        state = try store.loadState()
        #expect(state.candidate?.failureCount == 1)
        #expect(state.candidate?.pendingAttemptID != intentID)
        #expect(state.candidate?.pendingAttemptID != nil)
        #expect(context.restarts.value == restartsBefore + 1)
        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 502
        ) == .stabilizing(since: nil))
        #expect(try store.loadState().candidate?.failureCount == 1)
        #expect(try context.fixture.persistentStateIsIntact())
    }

    @Test("an unproven launch intent does not time out a serving process", arguments: [false, true])
    func unprovenLaunchIntentDoesNotTimeOut(snapshotUnavailable: Bool) async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let baseline = ProviderLaunchSnapshot(
            label: "io.darkbloom.provider", runs: 10, process: nil)
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        let prepared = state.prepareLaunchIntent(now: 100, baseline: baseline)
        #expect(prepared)
        try store.writeState(state)
        let restartedWatchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            launchSnapshot: { snapshotUnavailable ? nil : baseline })

        for now in [200.0, 501.0, 1_000.0] {
            #expect(restartedWatchdog.observeHealthyProvider(
                providerRunning: true, daemonState: nil, now: now
            ) == .stabilizing(since: nil))
        }
        state = try store.loadState()
        #expect(state.candidate?.pendingAttemptID == nil)
        #expect(state.candidate?.attemptStartedAt == nil)
        #expect(state.candidate?.failureCount == 0)
        #expect(state.quarantine == nil)
        #expect(context.restarts.value == 1)
    }

    @Test("a reconciled launch still promotes on continuous matching heartbeats")
    func interruptedLaunchReceiptPromotes() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let baseline = ProviderLaunchSnapshot(
            label: "io.darkbloom.provider", runs: 10, process: nil)
        let launched = ProviderLaunchSnapshot(
            label: baseline.label, runs: 11, process: Self.replacedProcess)
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        let prepared = state.prepareLaunchIntent(now: 100, baseline: baseline)
        #expect(prepared)
        try store.writeState(state)
        let restartedWatchdog = makeService(
            updater: context.updater, restarts: context.restarts,
            stabilizationSeconds: 60, launchSnapshot: { launched })
        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true, daemonState: nil, now: 200
        ) == .stabilizing(since: nil))
        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true,
            daemonState: DaemonState(pid: Self.replacedProcess.pid, processIdentity: Self.replacedProcess, version: "2.0.0", writtenAt: 210, startedAt: 150),
            now: 210
        ) == .stabilizing(since: 210))
        #expect(restartedWatchdog.observeHealthyProvider(
            providerRunning: true,
            daemonState: DaemonState(pid: Self.replacedProcess.pid, processIdentity: Self.replacedProcess, version: "2.0.0", writtenAt: 271, startedAt: 150),
            now: 271
        ) == .promoted(version: "2.0.0"))
        #expect(try store.loadState().candidate == nil)
        #expect(context.restarts.value == 1)
    }

    @Test("pending fresh candidate without a blocked rollback is not bridged from the healthy path")
    func freshPendingCandidateIsNotBridged() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        // A candidate awaiting its (provider-owned) restart: pendingAttemptID
        // cleared, but NO refused rollback. The watchdog must not kill a
        // serving provider to force an update.
        let store = recoveryStore(context.fixture)
        var state = try store.loadState()
        state.cancelPendingAttempt()
        try store.writeState(state)

        let oldProviderHeartbeat = DaemonState(
            pid: 4242,
            version: "1.0.0",  // serving OLD version — not the candidate
            writtenAt: 200,
            startedAt: 150
        )
        let health = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: oldProviderHeartbeat,
            now: 200
        )
        #expect(health == .stabilizing(since: nil))
    }

    @Test("interrupted rollback is replayed on the next tick")
    func interruptedRollbackRecovers() async throws {
        enum InjectedFault: Error { case midRollback }
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }

        // Forward-install v2 with a clean updater.
        let restarts = RecoveryRestartCounter()
        let installService = makeService(
            updater: fixture.updater(baseURL: baseURL),
            restarts: restarts
        )
        let install = await installService.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )
        #expect(install == .restartIssued(updatedTo: "2.0.0", rolledBackTo: nil))

        // Fail v2 three times with an updater that dies mid-ROLLBACK, right
        // after the live layout was replaced (transaction journaled, staging
        // already consumed by the rename).
        let fault = OneShotFault()
        let faultingUpdater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            recoveryFaultInjector: { point in
                if point == .liveLayoutReplaced, fault.claim() {
                    throw InjectedFault.midRollback
                }
            },
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: faultingUpdater, restarts: restarts)
        _ = await service.recoverDownProvider(autoUpdateEnabled: false, now: 200)
        _ = await service.recoverDownProvider(autoUpdateEnabled: false, now: 300)
        guard case .retryBackoff = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 400
        ) else {
            Issue.record("expected the injected mid-rollback fault to defer")
            return
        }

        // The next tick must REPLAY the stranded rollback and restart.
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 500
        )
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
        let state = try recoveryStore(fixture).loadState()
        #expect(state.candidate == nil)
        #expect(state.current?.version == "1.0.0")
        #expect(state.quarantine?.version == "2.0.0")
    }

    @Test("predecessor enclave and full tree are verified")
    func predecessorEnclaveVerification() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        let store = recoveryStore(context.fixture)
        let state = try store.loadState()
        guard let predecessor = state.predecessor else {
            Issue.record("missing predecessor")
            return
        }
        try Data("tampered enclave".utf8).write(
            to: context.fixture.installRoot.appendingPathComponent(
                "recovery/predecessor/Darkbloom.app/Contents/MacOS/darkbloom-enclave"
            )
        )
        #expect(throws: (any Error).self) {
            try store.verifyPredecessor(predecessor)
        }
    }

    @Test("missing predecessor enters retry backoff without touching live install")
    func missingPredecessorBackoff() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let app = fixture.installRoot.appendingPathComponent("Darkbloom.app")
        let appBin = app.appendingPathComponent("Contents/MacOS")
        let record = InstalledReleaseRecord(
            version: "1.0.0",
            releaseBundleHash: nil,
            installedBundleHash: try UpdateAtomicFilesystem.treeHash(root: app),
            binaryHash: try UpdateAtomicFilesystem.sha256(
                file: appBin.appendingPathComponent("darkbloom")),
            enclaveHash: try UpdateAtomicFilesystem.sha256(
                file: appBin.appendingPathComponent("darkbloom-enclave")),
            metallibHash: try UpdateAtomicFilesystem.sha256(
                file: appBin.appendingPathComponent("mlx.metallib")),
            installGeneration: 1,
            installedAt: 1
        )
        var state = UpdateRecoveryState(
            installGeneration: 1,
            candidate: PendingReleaseCandidate(
                release: record,
                failureCount: 2,
                launchIntent: nil,
                pendingAttemptID: "third-attempt",
                attemptStartedAt: 50,
                healthySince: nil,
                healthyProcessStartedAt: nil,
                retryNotBefore: nil,
                rollbackBlockedReason: nil
            )
        )
        let store = recoveryStore(fixture)
        try store.writeState(state)

        let restarts = RecoveryRestartCounter()
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: updater, restarts: restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 100
        )

        guard case .retryBackoff(let until, let reason) = outcome else {
            Issue.record("expected missing-predecessor backoff, got \(outcome)")
            return
        }
        #expect(until == 400)
        #expect(reason.contains("no recorded predecessor"))
        #expect(restarts.value == 0)
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
        state = try store.loadState()
        #expect(state.candidate?.failureCount == 3)
        #expect(state.candidate?.retryNotBefore == 400)

        let stillWaiting = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 399
        )
        guard case .retryBackoff(let waitingUntil, _) = stillWaiting else {
            Issue.record("expected active backoff, got \(stillWaiting)")
            return
        }
        #expect(waitingUntil == 400)
        #expect(restarts.value == 0)

        let retried = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 400
        )
        #expect(retried == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)

        let fourthFailure = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 500
        )
        guard case .retryBackoff(let nextUntil, _) = fourthFailure else {
            Issue.record("expected longer second backoff, got \(fourthFailure)")
            return
        }
        #expect(nextUntil == 1_100)
        #expect(try store.loadState().candidate?.failureCount == 4)
    }

    @Test("install refusal after layout exchange is recovered before kickstart")
    func replaceFailedRecoversTransactionBeforeKickstart() async throws {
        enum InjectedFault: Error { case afterExchange }
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }

        // The commit exchanges the live layout, then fails before finalizing
        // (models a state-write/fsync failure after the rename). One-shot:
        // the recovery replay through the same store must not re-fire.
        let fault = OneShotFault()
        let updater = SelfUpdater(
            coordinatorBaseURL: baseURL.absoluteString,
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            now: { 100 },
            recoveryFaultInjector: { point in
                if point == .liveLayoutReplaced, fault.claim() {
                    throw InjectedFault.afterExchange
                }
            }
        )
        let restarts = RecoveryRestartCounter()
        let service = makeService(updater: updater, restarts: restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )

        // The refused install stranded a journaled transaction with the live
        // layout already exchanged. Pre-fix, the tick kickstarted that
        // unfinalized tree with NO candidate attempt recorded — a crash of
        // the new binary would never be charged toward rollback. The fix
        // replays the journal before kickstart.
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)
        let store = recoveryStore(fixture)
        #expect(!FileManager.default.fileExists(
            atPath: store.recoveryRoot
                .appendingPathComponent("transaction.json").path
        ))
        let state = try store.loadState()
        #expect(state.candidate?.release.version == "2.0.0")
        #expect(state.candidate?.pendingAttemptID != nil)
        #expect(try fixture.liveBinaryContents() == "2.0.0-darkbloom")
    }

    @Test("unopenable recovery infrastructure still restarts the provider")
    func degradedRecoveryInfraStillRestarts() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        // Occupy the recovery root with a regular FILE so the lock directory
        // can never be created — the full-disk / permissions failure class.
        try Data("not a directory".utf8).write(
            to: fixture.installRoot.appendingPathComponent("recovery")
        )

        let restarts = RecoveryRestartCounter()
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: updater, restarts: restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )

        // Pre-fix this surfaced as a nil-owner lock-busy wait and the
        // provider stayed down forever, even though the plain launchd
        // kickstart needs no update recovery state at all.
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
    }

    @Test("no-candidate restart survives an unwritable recovery state")
    func noCandidateRestartSurvivesUnwritableState() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let store = recoveryStore(fixture)

        // Materialize the recovery dir + lock file while the dir is still
        // writable (the session open only needs to reopen the existing lock).
        try UpdateProcessLock.acquire(
            at: store.lockPath,
            operation: "seed-lock"
        ).release()

        // Then the recovery dir becomes unwritable (full-disk/permissions
        // class). No candidate exists, so ALL launch bookkeeping is vacuous —
        // the plain restart must still go through.
        let fm = FileManager.default
        try fm.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: store.recoveryRoot.path
        )
        defer {
            try? fm.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: store.recoveryRoot.path
            )
        }

        let restarts = RecoveryRestartCounter()
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: updater, restarts: restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 100
        )

        // Pre-fix, the vacuous prepareLaunchIntent write threw on the
        // read-only dir and the watchdog returned .failed without ever
        // kickstarting — a host that needed nothing but `launchctl
        // kickstart` stayed down for as long as the disk stayed full.
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)
    }

    @Test("live lock owner still defers the watchdog — degraded fallback never fires past contention")
    func liveLockOwnerStillDefers() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let store = recoveryStore(fixture)
        let held = try UpdateProcessLock.acquire(
            at: store.lockPath,
            operation: "live-manual-update"
        )
        defer { held.release() }

        let restarts = RecoveryRestartCounter()
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: updater, restarts: restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )
        guard case .lockBusy(let reason) = outcome else {
            Issue.record("expected deferral to the live lock owner, got \(outcome)")
            return
        }
        #expect(reason.contains("live-manual-update"))
        #expect(restarts.value == 0)
    }

    @Test("candidate launch is stamped when kickstart happens, not at tick entry")
    func launchStampUsesFreshTimeAfterSlowDownload() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }

        let restarts = RecoveryRestartCounter()
        let service = WatchdogRecoveryService(
            updater: fixture.updater(baseURL: baseURL),
            dependencies: .init(
                kickstartIfLoaded: {
                    restarts.increment()
                    return true
                },
                launchSnapshot: { nil },
                // Models a slow-but-successful release download (the watchdog
                // URLSession allows up to 600s): each call injects real
                // elapsed time between tick entry and the kickstart, exactly
                // where a long download sits in production.
                providerStillLoaded: {
                    Thread.sleep(forTimeInterval: 0.8)
                    return true
                },
                processAlive: { _ in true },
                log: { _ in }
            )
        )
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )
        #expect(outcome == .restartIssued(updatedTo: "2.0.0", rolledBackTo: nil))

        // ≥1.6s of real time elapsed inside the call before the kickstart.
        // Pre-fix, the launch was stamped with the tick-entry `now` (exactly
        // 100), so a download longer than the startup window would have eaten
        // the whole window before the candidate even launched, and the next
        // tick would charge a false failed start.
        let state = try recoveryStore(fixture).loadState()
        guard let stamp = state.candidate?.attemptStartedAt else {
            Issue.record("expected an armed candidate launch attempt")
            return
        }
        #expect(stamp >= 101.5)
        #expect(stamp < 160)  // derived from `now` + elapsed, not the wall clock
    }

    @Test("surviving watchdog does not re-candidatize the promoted release")
    func promotedReleaseNotReinstalledByStaleWatchdogVersion() async throws {
        // stabilization 0 → the first fresh matching heartbeat promotes.
        let context = try await installedCandidate(stabilizationSeconds: 0)
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        let heartbeat = DaemonState(
            pid: Self.replacedProcess.pid,
            processIdentity: Self.replacedProcess,
            version: "2.0.0",
            writtenAt: 200,
            startedAt: 150
        )
        let health = context.service.observeHealthyProvider(
            providerRunning: true,
            daemonState: heartbeat,
            now: 200
        )
        #expect(health == .promoted(version: "2.0.0"))

        // The persistent watchdog process still runs the OLD binary, so its
        // compiled version is 1.0.0 while 2.0.0 is installed and promoted on
        // disk. Pre-fix, checkForUpdate compared latest against the process
        // version, re-downloaded 2.0.0, and re-armed it as an UNPROVEN
        // candidate — a later unrelated crash could then quarantine it.
        guard case .upToDate(let version) = await context.updater.checkForUpdate() else {
            Issue.record("expected upToDate for the already-promoted release")
            return
        }
        #expect(version == "2.0.0")

        let outcome = await context.service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 300
        )
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate == nil)
        #expect(state.current?.version == "2.0.0")
    }

    @Test("newer release supersedes a stuck failing candidate")
    func newerReleaseSupersedesStuckCandidate() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        // v2 fails a start; the coordinator then publishes v3 as the fix.
        _ = await context.service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 200
        )
        #expect(try recoveryStore(context.fixture)
            .loadState().candidate?.failureCount == 1)

        let newer = try UpdateRecoveryFixture(oldVersion: "1.0.0", newVersion: "3.0.0")
        defer { newer.cleanup() }
        let newerMock = MockCoordinator(
            release: newer.mockReleaseFixture(),
            releaseArtifact: newer.artifact
        )
        let newerBase = try await newerMock.start()
        defer { Task { await newerMock.shutdown() } }
        let updater = SelfUpdater(
            coordinatorBaseURL: newerBase.absoluteString,
            installRoot: context.fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: "1.0.0"
        )

        // Pre-fix, a pending candidate short-circuited to .restartRequired
        // before ever contacting /v1/releases/latest, so a host wedged on a
        // failing candidate could never discover the fixed release.
        guard case .updateAvailable(_, let latest) = await updater.checkForUpdate() else {
            Issue.record("expected v3 to supersede the pending v2 candidate")
            return
        }
        #expect(latest.version == "3.0.0")

        let service = makeService(updater: updater, restarts: context.restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 300
        )
        #expect(outcome == .restartIssued(updatedTo: "3.0.0", rolledBackTo: nil))
        #expect(try context.fixture.liveBinaryContents() == "3.0.0-darkbloom")

        let state = try recoveryStore(context.fixture).loadState()
        #expect(state.candidate?.release.version == "3.0.0")
        // The superseded, already-failing v2 is quarantined by installCandidate.
        #expect(state.quarantine?.version == "2.0.0")
        #expect(state.predecessor?.release.version == "1.0.0")
    }

    @Test("pending candidate still restarts when the coordinator is unreachable")
    func pendingCandidateRestartsOffline() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }

        // The supersede check adds a network fetch to the pending-candidate
        // path; an unreachable coordinator must never block the restart.
        let offline = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: context.fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: "1.0.0",
            releaseCheck: .withoutPauses
        )
        guard case .restartRequired(let current, let installed)
                = await offline.checkForUpdate()
        else {
            Issue.record("offline pending candidate must still require restart")
            return
        }
        #expect(current == "1.0.0")
        #expect(installed == "2.0.0")

        let service = makeService(updater: offline, restarts: context.restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 300
        )
        guard case .restartIssued(let updatedTo, _) = outcome else {
            Issue.record("expected offline restart, got \(outcome)")
            return
        }
        #expect(updatedTo == "2.0.0")
        #expect(try context.fixture.liveBinaryContents() == "2.0.0-darkbloom")
    }

    @Test("quarantine blocks bad version and strictly newer release escapes")
    func quarantineAndNewerEscape() async throws {
        let context = try await installedCandidate()
        defer { context.fixture.cleanup() }
        defer { Task { await context.mock.shutdown() } }
        _ = await context.service.recoverDownProvider(autoUpdateEnabled: false, now: 200)
        _ = await context.service.recoverDownProvider(autoUpdateEnabled: false, now: 300)
        _ = await context.service.recoverDownProvider(autoUpdateEnabled: false, now: 400)

        let blocked = await context.updater.checkForUpdate()
        guard case .quarantined(let version, _) = blocked else {
            Issue.record("expected v2 quarantine, got \(blocked)")
            return
        }
        #expect(version == "2.0.0")

        let newer = try UpdateRecoveryFixture(oldVersion: "1.0.0", newVersion: "3.0.0")
        defer { newer.cleanup() }
        let newerMock = MockCoordinator(
            release: newer.mockReleaseFixture(),
            releaseArtifact: newer.artifact
        )
        let newerBase = try await newerMock.start()
        defer { Task { await newerMock.shutdown() } }
        let updater = SelfUpdater(
            coordinatorBaseURL: newerBase.absoluteString,
            installRoot: context.fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: "1.0.0"
        )
        let service = makeService(updater: updater, restarts: context.restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 500
        )
        #expect(outcome == .restartIssued(updatedTo: "3.0.0", rolledBackTo: nil))
        #expect(try context.fixture.liveBinaryContents() == "3.0.0-darkbloom")
    }

    @Test("auto-update disabled restarts without querying or replacing")
    func autoUpdateDisabled() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let restarts = RecoveryRestartCounter()
        let service = makeService(updater: updater, restarts: restarts)

        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: false,
            now: 100
        )
        #expect(outcome == .restartIssued(updatedTo: nil, rolledBackTo: nil))
        #expect(restarts.value == 1)
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
        #expect(try recoveryStore(fixture).loadState().candidate == nil)
    }

    @Test("watchdog defers while another process owns update lock")
    func watchdogLockContention() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let store = recoveryStore(fixture)
        let held = try UpdateProcessLock.acquire(
            at: store.lockPath,
            operation: "manual-update"
        )
        defer { held.release() }

        let restarts = RecoveryRestartCounter()
        let updater = SelfUpdater(
            coordinatorBaseURL: "http://127.0.0.1:1",
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false,
            currentVersion: fixture.oldVersion,
            releaseCheck: .withoutPauses
        )
        let service = makeService(updater: updater, restarts: restarts)
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )
        guard case .lockBusy(let reason) = outcome else {
            Issue.record("expected lock contention, got \(outcome)")
            return
        }
        #expect(reason.contains("manual-update"))
        #expect(restarts.value == 0)
    }

    @Test("intentional stop racing download cancels install")
    func intentionalStopDuringDownload() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }
        let updater = fixture.updater(baseURL: baseURL)
        let session = try updater.beginUpdateSession(
            operation: "watchdog-stop-race"
        )
        defer { session.release() }
        try session.recover(now: 100)

        let result = await updater.update(
            session: session,
            beforeInstall: { false }
        )
        guard case .cancelled(let reason) = result else {
            Issue.record("expected stop-race cancellation, got \(result)")
            return
        }
        #expect(reason.contains("intentionally stopped"))
        #expect(try fixture.liveBinaryContents() == "1.0.0-darkbloom")
        #expect(try recoveryStore(fixture).loadState().candidate == nil)
    }

    @Test("explicit manual override reinstalls quarantined version")
    func manualOverride() async throws {
        let fixture = try UpdateRecoveryFixture()
        defer { fixture.cleanup() }
        let store = recoveryStore(fixture)
        var state = UpdateRecoveryState()
        state.quarantine = FailedReleaseQuarantine(
            version: "2.0.0",
            failureCount: 3,
            quarantinedAt: 10,
            reason: "three failed starts"
        )
        try store.writeState(state)

        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }
        let updater = fixture.updater(baseURL: baseURL)

        guard case .quarantined = await updater.checkForUpdate() else {
            Issue.record("non-override check did not honor quarantine")
            return
        }
        let result = await updater.update(manualOverride: true)
        #expect(result.isUpdated(to: "2.0.0"))
        #expect(try fixture.liveBinaryContents() == "2.0.0-darkbloom")
        let installed = try store.loadState()
        #expect(installed.quarantine == nil)
        #expect(installed.candidate?.pendingAttemptID == nil)
        #expect(installed.candidate?.attemptStartedAt == nil)
    }

    @Test("intentional stop remains unmanaged")
    func intentionalStop() {
        let decision = WatchdogPolicy.decide(
            autoRestartEnabled: true,
            providerLoaded: false,
            providerRunning: false,
            downSince: 1,
            now: 1_000
        )
        #expect(decision == .notManaged)
    }

    private struct InstalledContext {
        let fixture: UpdateRecoveryFixture
        let mock: MockCoordinator
        let updater: SelfUpdater
        let service: WatchdogRecoveryService
        let restarts: RecoveryRestartCounter
    }

    private func installedCandidate(
        stabilizationSeconds: Double = 180,
        candidateStartupTimeoutSeconds: Double = 300
    ) async throws -> InstalledContext {
        let fixture = try UpdateRecoveryFixture()
        let mock = MockCoordinator(
            release: fixture.mockReleaseFixture(),
            releaseArtifact: fixture.artifact
        )
        let baseURL = try await mock.start()
        let updater = fixture.updater(baseURL: baseURL)
        let restarts = RecoveryRestartCounter()
        let service = makeService(
            updater: updater,
            restarts: restarts,
            stabilizationSeconds: stabilizationSeconds,
            candidateStartupTimeoutSeconds: candidateStartupTimeoutSeconds
        )
        let outcome = await service.recoverDownProvider(
            autoUpdateEnabled: true,
            now: 100
        )
        guard outcome == .restartIssued(updatedTo: "2.0.0", rolledBackTo: nil) else {
            await mock.shutdown()
            fixture.cleanup()
            throw TestSetupError.initialUpdateFailed("\(outcome)")
        }
        return InstalledContext(
            fixture: fixture,
            mock: mock,
            updater: updater,
            service: service,
            restarts: restarts
        )
    }

    private func makeService(
        updater: SelfUpdater,
        restarts: RecoveryRestartCounter,
        stabilizationSeconds: Double = 180,
        candidateStartupTimeoutSeconds: Double = 300,
        isPastTickDeadline: @escaping @Sendable () -> Bool = { false },
        launchSnapshot: @escaping @Sendable () -> ProviderLaunchSnapshot? = {
            ProviderLaunchSnapshot(label: "io.darkbloom.provider", runs: nil, process: Self.replacedProcess)
        },
        processAlive: @escaping @Sendable (Int32) -> Bool = { _ in true },
        readProcessIdentity: (@Sendable (Int32) -> ProcessIdentity?)? = nil,
        runMarker: @escaping @Sendable () -> ProviderRunMarker.Record? = { nil },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> WatchdogRecoveryService {
        WatchdogRecoveryService(
            updater: updater,
            dependencies: .init(
                kickstartIfLoaded: {
                    restarts.increment()
                    return true
                },
                // Injected: tests must never shell out to the real
                // `launchctl print` for the host's provider job.
                launchSnapshot: launchSnapshot,
                processAlive: processAlive,
                readProcessIdentity: readProcessIdentity ?? { pid in
                    guard let process = launchSnapshot()?.process, process.pid == pid else { return nil }
                    return process
                },
                isPastTickDeadline: isPastTickDeadline,
                providerRunMarker: runMarker,
                log: log
            ),
            stabilizationSeconds: stabilizationSeconds,
            candidateStartupTimeoutSeconds: candidateStartupTimeoutSeconds
        )
    }

    private func recoveryStore(
        _ fixture: UpdateRecoveryFixture
    ) -> UpdateRecoveryStore {
        UpdateRecoveryStore(
            installRoot: fixture.installRoot,
            verifyCodeSignatures: false
        )
    }

    private func fixturePredecessorCount(
        _ fixture: UpdateRecoveryFixture
    ) throws -> Int {
        let recovery = fixture.installRoot.appendingPathComponent("recovery")
        return try FileManager.default.contentsOfDirectory(atPath: recovery.path)
            .filter { $0 == "predecessor" }
            .count
    }

    private enum TestSetupError: Error {
        case initialUpdateFailed(String)
    }
}

private extension UpdateResult {
    func isUpdated(to version: String) -> Bool {
        if case .updated(_, let installed) = self {
            return installed == version
        }
        return false
    }
}

/// The lines a watchdog recovery logged.
private final class WatchdogLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// The provider process launchd runs, which a test starts and replaces; only that process lives.
private final class LaunchedProviderProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: ProcessIdentity?
    func start(_ process: ProcessIdentity) { lock.withLock { self.process = process } }
    var snapshot: ProviderLaunchSnapshot? {
        lock.withLock { ProviderLaunchSnapshot(label: "io.darkbloom.provider", runs: nil, process: process) }
    }
    func isAlive(_ pid: Int32) -> Bool { lock.withLock { process?.pid == pid } }
}
