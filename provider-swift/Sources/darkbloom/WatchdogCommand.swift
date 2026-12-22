import Foundation
import ArgumentParser
import ProviderCore

/// Persistent launchd watchdog. Cadence is owned by a monotonic in-process
/// scheduler because GUI-domain StartInterval jobs can become permanently
/// stranded in launchd's on-demand-only mode.
struct Watchdog: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watchdog",
        abstract: "Internal: persistent provider recovery watchdog.",
        shouldDisplay: false
    )

    @OptionGroup var configOptions: ConfigOptions

    mutating func run() async throws {
        Darkbloom.ensureLogging()
        let configPath = configOptions.config
        let scheduler = Task {
            await WatchdogScheduler(
                interval: .seconds(WatchdogAgent.checkIntervalSeconds)
            ).run {
                await Self.runTick(configPath: configPath)
            }
        }
        await WatchdogSignalTrap.waitForTermination()
        scheduler.cancel()
        await scheduler.value
    }

    /// Safe-point tick budget. Larger than the bounded URLSession's
    /// whole-transfer timeout so a normal (slow) download completes; a tick
    /// that exceeds it skips further network work at the next safe point and
    /// proceeds straight to the restart action. Never interrupts a journaled
    /// commit mid-flight.
    static let tickDeadlineSeconds: Double =
        SelfUpdater.watchdogResourceTimeoutSeconds + 120

    /// A dead single-Mac job is left down only while the pair actually runs here (`ClusterService.pairServesHere`): on
    /// a Mac whose pair isn't running, or was given up, single-Mac serving comes back.
    static func pairOwnsServing(providerActive: Bool, jobIsClusterMember: Bool, pairServes: Bool) -> Bool {
        !providerActive && !jobIsClusterMember && pairServes
    }

    /// The watchdog installs releases only for single-Mac serving: never for a cluster member's job, and never while the
    /// pair actually runs here (`ClusterService.pairServesHere`), whose cluster service updates both Macs together; an
    /// install by the watchdog then would leave the pair on two versions. A Mac whose pair is gone simply updates.
    static func updates(autoUpdate: Bool, jobIsClusterMember: Bool, pairServes: Bool) -> Bool {
        autoUpdate && !jobIsClusterMember && !pairServes
    }

    /// The watchdog brings back a job launchd lost (`AbsentProviderRecovery`) only for single-Mac serving: never a
    /// cluster member's job, and never while the pair runs here (`ClusterService.pairServesHere`), whose part owns the
    /// serving lock. The recovery checks both again under the lifecycle lease, last just before its bootstrap.
    static func recoversAbsentJob(jobIsClusterMember: Bool, pairServes: Bool) -> Bool {
        !jobIsClusterMember && !pairServes
    }

    /// This tick's outage evidence and grace. A loaded job with no live process
    /// (`liveness.running`: launchd, plus the fresh daemon-state fallback) whose
    /// last serve run never recorded a clean stop (`provider-run.json` still says
    /// `running`) exited unexpectedly; a hang (live process) or a recorded stop
    /// keeps the full window (`WatchdogPolicy.graceSeconds`). A first down tick
    /// arms `downSince = now`, so the window is sized from that same instant and
    /// the logged grace matches the one later ticks apply.
    static func outageGrace(
        liveness: WatchdogProbe.ProviderLiveness,
        providerLoaded: Bool,
        runMarker: ProviderRunMarker,
        state: WatchdogState,
        downSince: Double?,
        now: Double
    ) -> (evidence: WatchdogDownEvidence, graceSeconds: Double) {
        let evidence = WatchdogPolicy.downEvidence(
            providerLoaded: providerLoaded,
            processRunning: liveness.running,
            lastRunMarkedRunning: runMarker.read()?.state == .running
        )
        let graceSeconds = WatchdogPolicy.graceSeconds(
            for: evidence, current: state, effectiveDownSince: downSince ?? now)
        return (evidence, graceSeconds)
    }

    static func runTick(configPath: String?) async {
        let now = Date().timeIntervalSince1970
        let tickDeadline = ContinuousClock.now
            + .seconds(Int64(Self.tickDeadlineSeconds))
        let settings = Self.settings(configPath: configPath)
        // A cluster member's supervisor owns its update (both members drain
        // and update together at the cluster's slot, S18); a watchdog that
        // updated one member alone would leave the pair on mixed code.
        let pairServes = ClusterService.pairServesHere()
        let jobIsClusterMember = LaunchAgent.installedJobIsClusterMember()
        let autoUpdate = Self.updates(autoUpdate: settings.autoUpdate, jobIsClusterMember: jobIsClusterMember,
                                      pairServes: pairServes)
        // A single-Mac job launchd lost while it was enabled (booted out, not stopped) comes back after the same
        // grace, under the lifecycle lease stop and update hold; its launchctl calls are bounded
        // (`AbsentProviderRecovery`). Never for a cluster member's job, or while the pair runs here: the pair's
        // own supervision owns those, as in the loaded path below.
        if Self.recoversAbsentJob(jobIsClusterMember: jobIsClusterMember, pairServes: pairServes) {
            do {
                let outcome = try AbsentProviderRecovery.handleTick(
                    updater: SelfUpdater(coordinatorBaseURL: settings.coordinatorURL),
                    autoRestart: { Self.settings(configPath: configPath).autoRestart })
                if outcome == .unknown {
                    Self.log("absent provider bootstrap outcome unknown; guard retained, issuance not recorded")
                }
                if outcome != .loaded { return }
            } catch {
                Self.log("absent provider recovery deferred: \(error)")
                return
            }
        }
        let liveness = WatchdogProbe.probeProvider(now: now)
        let daemonState = DaemonStateFile.read()
        let launchSnapshotProcess = LaunchAgent.launchSnapshot()?.process
        let providerActive = WatchdogProbe.providerActive(
            processRunning: liveness.running,
            daemonState: daemonState,
            now: now,
            launchSnapshotProcess: launchSnapshotProcess
        )
        // Attribute a stale lock to the same launchd job used for the liveness check.
        let providerIdentity = WatchdogProbe.providerIdentity(
            daemonState: daemonState,
            launchSnapshotProcess: launchSnapshotProcess
        )
        let state = WatchdogStateStore.read()
        // Ignore a downSince left over from a previous boot (fresh window per outage).
        let bootTime = now - ProcessInfo.processInfo.systemUptime
        let downSince = WatchdogPolicy.effectiveDownSince(state.downSince, bootTime: bootTime)

        // A single-Mac provider job left loaded on a Mac whose pair is started is not revived: it would take the serving
        // lock the pair's part needs the moment that part lets it go (`ClusterService.pairServesHere`).
        let pairOwnsServing = Self.pairOwnsServing(providerActive: providerActive, jobIsClusterMember: jobIsClusterMember,
                                                   pairServes: pairServes)
        let providerLoaded = liveness.loaded && !pairOwnsServing
        let (evidence, graceSeconds) = Self.outageGrace(
            liveness: liveness, providerLoaded: providerLoaded,
            runMarker: ProviderRunMarker(directory: DaemonStateFile.path().deletingLastPathComponent()),
            state: state, downSince: downSince, now: now)
        let decision = WatchdogPolicy.decide(
            autoRestartEnabled: settings.autoRestart,
            providerLoaded: providerLoaded,
            providerRunning: providerActive,
            downSince: downSince,
            now: now,
            graceSeconds: graceSeconds
        )
        let updater = SelfUpdater(
            coordinatorBaseURL: settings.coordinatorURL,
            urlSession: SelfUpdater.watchdogURLSession()
        )
        // Model attribution for a guard-trip telemetry event: the daemon died
        // before anyone could ask it what it was loading, so the last state
        // snapshot's current model is the best available witness.
        let lastKnownModel = daemonState?.currentModel
        // The version-scoped chain the recovery flow resolved (effective
        // count + the installed version it is scoped to). Captured out of
        // the dependency callback; consumed ONLY when the outcome reports an
        // issued restart, so a deferred/moot recovery persists nothing.
        let resolvedChain = CrashLoopChainCapture()
        let recovery = WatchdogRecoveryService(
            updater: updater,
            dependencies: .init(
                kickstartIfLoaded: { try LaunchAgent.kickstartIfLoaded() },
                providerStillLoaded: {
                    LaunchAgent.isLoaded()
                },
                terminateStaleLockOwner: { owner in
                    guard owner.processIdentity == providerIdentity,
                          let identity = owner.processIdentity
                    else {
                        return false
                    }
                    return ProcessLifecycle.terminate(identity)
                },
                isPastTickDeadline: { ContinuousClock.now > tickDeadline },
                tripKVBackendGuard: { crashCount, tripNow, guardedVersion in
                    KVBackendCrashLoopGuard.stageTrip(
                        crashCount: crashCount,
                        now: tripNow,
                        guardedVersion: guardedVersion,
                        lastKnownModel: lastKnownModel)
                },
                noteCrashLoopChain: { count, version in
                    resolvedChain.set(count: count, version: version)
                },
                providerRunMarker: {
                    ProviderRunMarker(directory: DaemonStateFile.path().deletingLastPathComponent()).read()
                },
                log: { Self.log($0) }
            ),
            candidateStartupTimeoutSeconds: settings.candidateStartupTimeoutSeconds
        )

        let grace = Int(graceSeconds)
        var persistenceDecision = decision
        // Counter value the final state write persists for `.restart`; nil
        // keeps the current one. Only an ISSUED restart advances the chain —
        // a deferred (lock-busy / rollback-backoff) or moot (no longer
        // loaded) outcome restarted nothing, so it must not walk the counter
        // toward the backend guard.
        var issuedCrashLoopCount: Int?
        // Installed daemon version the issued restart booted (resolved by
        // the recovery flow); persisted alongside the counter so the next
        // tick's chain is version-scoped. nil (degraded restart path never
        // resolved one) preserves the recorded version.
        var issuedCrashLoopVersion: String?
        // Timestamp the final state write persists as `lastRestartAt`. The
        // tick-entry `now` is only the default: the recovery path may legally
        // spend minutes in the update download (bounded by the watchdog
        // URLSession's 600s resource timeout) BEFORE the kickstart, and the
        // crash-loop chain measures the daemon's uptime as
        // `downSince − lastRestartAt` — a stamp 600s before the daemon
        // actually launched inflates its apparent uptime by that much and can
        // wrongly reset the chain to 1 (a crash-loop bound is only 900s).
        // Re-read the clock when the outcome reports an issued restart: the
        // kickstart happened milliseconds ago at that point.
        var persistedNow = now
        switch decision {
        case .restart:
            let crashLoopCount = WatchdogPolicy.crashLoopCount(
                current: state,
                effectiveDownSince: downSince
            )
            let outcome = await recovery.recoverDownProvider(
                autoUpdateEnabled: autoUpdate,
                inactiveProviderIdentity: providerIdentity,
                providerProcessAlive: liveness.running,
                crashLoopRestartCount: crashLoopCount,
                lastRestartVersion: state.lastRestartVersion,
                now: now
            )
            if case .restartIssued = outcome {
                // Prefer the recovery flow's version-scoped chain (reset to
                // 1 when the installed version changed); the raw count is
                // only the degraded-path fallback where no session — and so
                // no version — could be resolved.
                let chain = resolvedChain.value
                issuedCrashLoopCount = chain?.count ?? crashLoopCount
                issuedCrashLoopVersion = chain?.version
                persistedNow = Date().timeIntervalSince1970
            }
            persistenceDecision = Self.recordRecoveryOutcome(
                outcome,
                grace: grace,
                now: now
            )
        case .startGrace:
            Self.log(
                evidence == .confirmedUncleanExit
                    ? "provider exited without a clean stop — will restart in \(grace)s if it stays down"
                    : "provider appears down — will restart in \(grace)s if it stays down")
        case .waiting(let remaining):
            Self.log("provider still down — restart in ~\(Int(remaining))s")
        case .healthy:
            let health = recovery.observeHealthyProvider(
                providerRunning: liveness.running,
                daemonState: daemonState,
                now: now
            )
            switch health {
            case .inactiveCandidate(let launchedAt):
                Self.log(
                    "new version has no fresh heartbeat \(Int(now - launchedAt))s after launch — treating it as a failed start")
                // The candidate is already past its startup window here (that is
                // exactly what .inactiveCandidate means), so the process-alive
                // grace below is a no-op; passed for call-site consistency.
                let outcome = await recovery.recoverDownProvider(
                    autoUpdateEnabled: autoUpdate,
                    inactiveProviderIdentity: providerIdentity,
                    providerProcessAlive: liveness.running,
                    now: now
                )
                _ = Self.recordRecoveryOutcome(
                    outcome,
                    grace: grace,
                    now: now
                )
            case .blockedCandidateRetry(let reason):
                Self.log(
                    "blocked-rollback candidate's retry backoff expired with no heartbeat — retrying restart/rollback (\(reason))")
                let outcome = await recovery.recoverDownProvider(
                    autoUpdateEnabled: autoUpdate,
                    inactiveProviderIdentity: providerIdentity,
                    providerProcessAlive: liveness.running,
                    now: now
                )
                _ = Self.recordRecoveryOutcome(
                    outcome,
                    grace: grace,
                    now: now
                )
            case .failed(let reason):
                Self.log("candidate health persistence failed: \(reason)")
            case .noCandidate, .stabilizing, .promoted, .lockBusy:
                break
            }
            if downSince != nil { Self.log("provider recovered — cancelling pending restart") }
        case .disabled, .notManaged:
            break
        }

        if let newState = WatchdogPolicy.nextState(
            for: persistenceDecision,
            current: state,
            now: persistedNow,
            crashLoopCount: issuedCrashLoopCount,
            crashLoopVersion: issuedCrashLoopVersion
        ), !WatchdogStateStore.write(newState) {
            Self.log("warning: could not persist watchdog state (check ~/\(BuildEnvironment.current.installDirectoryName))")
        }
    }

    /// Thread-safe box for the chain the recovery flow reports through its
    /// `noteCrashLoopChain` dependency (a `@Sendable` callback cannot write
    /// a captured local directly).
    private final class CrashLoopChainCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var chain: (count: Int, version: String)?
        var value: (count: Int, version: String)? { lock.withLock { chain } }
        func set(count: Int, version: String) {
            lock.withLock { chain = (count, version) }
        }
    }

    struct Settings: Equatable {
        let autoRestart: Bool
        let autoUpdate: Bool
        let coordinatorURL: String
        /// Derived from the operator's `startup_preload_timeout_secs` so a
        /// raised preload window never reads as a hung candidate launch.
        let candidateStartupTimeoutSeconds: Double
    }

    static func recoveryBlocked(config: ProviderConfig, path: URL, job: LaunchAgent.ServingJob?) -> Bool {
        let local = (job?.mode ?? config.local?.mode) == .local
        let pinned = !local && LaunchAgent.usesPinnedModelSelection(configPath: path, launchManaged: true)
        let selected = LaunchAgent.effectiveModels(named: job?.models ?? [], saved: config.backend.enabledModels,
            all: job?.allModels == true, pinned: pinned)
        return Start.replacementBlocked(selected, config: config, path: path, local: local)
    }

    static func settings(
        configPath: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        installedJob: () -> LaunchAgent.ServingJob? = { LaunchAgent.installedServingJob() }
    ) -> Settings {
        let job = FlashNextLoadRefusal.enforced ? installedJob() : nil
        let configPath = job?.configPath ?? configPath
        let config: ProviderConfig
        if let configPath {
            let path = URL(fileURLWithPath: (configPath as NSString).expandingTildeInPath)
            config = (try? ConfigManager.load(from: path))
                ?? ProviderConfig(provider: ProviderSettings(name: BuildEnvironment.current.cliName))
        } else {
            config = ConfigManager.loadDefault()
        }
        // A persisted selection consisting solely of refused models cannot
        // start. Re-evaluate on every tick so a new selection recovers normally.
        let path = configPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? (try? ConfigManager.defaultConfigPath())
        let blocked = FlashNextLoadRefusal.enforced && path.map { recoveryBlocked(config: config, path: $0, job: job) } == true
        return Settings(
            autoRestart: config.provider.autoRestart && !blocked,
            autoUpdate: config.provider.autoUpdate
                && environment["DARKBLOOM_NO_UPDATE_CHECK"] == nil,
            coordinatorURL: config.coordinator.url,
            candidateStartupTimeoutSeconds:
                WatchdogRecoveryService.candidateStartupTimeout(
                    preloadTimeoutSecs: config.backend.startupPreloadTimeoutSecs
                )
        )
    }

    /// Read just `auto_restart` cheaply; fail open to enabled so a missing or
    /// malformed config never silently disables recovery.
    static func autoRestartEnabled(configPath: String?) -> Bool {
        settings(configPath: configPath).autoRestart
    }

    /// Map a recovery outcome to the decision the state write persists.
    /// Internal (not private) so the decision-table tests can pin the one
    /// property that matters: ONLY `.restartIssued` maps to `.restart` — the
    /// sole decision that stamps `lastRestartAt`. `.noLongerLoaded` restarted
    /// nothing (the job is unloaded — the `.notManaged` shape), and a stamp
    /// with no restart behind it would let a later unrelated crash read as
    /// continuing an old chain.
    static func recordRecoveryOutcome(
        _ outcome: WatchdogRecoveryService.DownOutcome,
        grace: Int,
        now: Double
    ) -> WatchdogDecision {
        switch outcome {
        case .restartIssued(let updatedTo, let rolledBackTo):
            var details: [String] = []
            if let updatedTo { details.append("updated to v\(updatedTo)") }
            if let rolledBackTo { details.append("rolled back to v\(rolledBackTo)") }
            let suffix = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
            log("provider down > \(grace)s — restart issued\(suffix)")
            return .restart
        case .noLongerLoaded:
            log("provider no longer loaded — skipping restart")
            return .notManaged
        case .retryBackoff(let until, let reason):
            log(
                "restart deferred for rollback safety until \(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: until))): \(reason)")
            return .waiting(remaining: max(0, until - now))
        case .lockBusy(let reason):
            log("restart deferred while another update operation finishes: \(reason)")
            return .waiting(remaining: 0)
        case .failed(let reason):
            log("restart recovery failed: \(reason)")
            return .waiting(remaining: 0)
        }
    }

    /// launchd routes stdout to ~/.darkbloom/watchdog.log; healthy ticks log nothing.
    private static func log(_ message: String) {
        print("[\(ISO8601DateFormatter().string(from: Date()))] watchdog: \(message)")
    }
}
