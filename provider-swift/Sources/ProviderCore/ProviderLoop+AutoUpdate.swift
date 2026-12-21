/// ProviderLoop -- background self-update.
///
/// Periodically checks for a newer signed bundle, drains in-flight work, stages
/// and commits the update, and manages the serving/draining phase transitions.

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
#if canImport(os)
import os
#endif

extension ProviderLoop {
    // MARK: - Background Auto-Update

    /// Initial delay before the first background update check (5 minutes).
    /// Avoids slowing down startup; lets the provider stabilize first.
    /// Only me's background service keeps the same cadence (`StandaloneServer+AutoUpdate`).
    static let autoUpdateInitialDelay: Duration = .seconds(300)

    /// Interval between subsequent update checks (30 minutes).
    static let autoUpdateInterval: Duration = .seconds(1800)

    /// How long to wait for in-flight requests to drain after installing a new
    /// binary before deferring the update. Accepted requests are never
    /// force-cancelled by the background updater.
    static let updateDrainTimeout: Duration = .seconds(120)

    /// Start the background auto-update monitor. Checks the coordinator for a
    /// newer release every 30 minutes (after an initial 5-minute delay). On a
    /// new release it downloads + verifies + installs the binary *while still
    /// serving*, then stops accepting new requests, drains in-flight work to
    /// zero, and finally hot-swaps (restart). See `AutoUpdateController`.
    ///
    /// The monitor is disabled when:
    ///   - `config.provider.autoUpdate` is false
    ///   - `DARKBLOOM_NO_UPDATE_CHECK` env var is set
    ///
    /// Unlike the old behaviour, a busy provider is NOT skipped: the check and
    /// download run concurrently with serving, and requests are only refused
    /// once the new binary is safely installed.
    ///
    /// Failures are logged at warning level and never crash the provider.
    internal func startAutoUpdateMonitor() {
        autoUpdateTask?.cancel()

        guard loopConfig.config.provider.autoUpdate else {
            logger.info("Background auto-update disabled (auto_update=false)")
            return
        }
        guard ProcessInfo.processInfo.environment["DARKBLOOM_NO_UPDATE_CHECK"] == nil else {
            logger.info("Background auto-update disabled (DARKBLOOM_NO_UPDATE_CHECK set)")
            return
        }

        let coordinatorURL = loopConfig.coordinatorURL
        let me = self
        autoUpdateTask = Task.detached {
            // Wait 5 minutes before first check.
            try? await taskSleep( Self.autoUpdateInitialDelay)

            while !Task.isCancelled {
                await me.performAutoUpdateCheck(coordinatorURL: coordinatorURL)
                // Sleep 30 minutes before next check.
                try? await taskSleep( Self.autoUpdateInterval)
            }
        }
        logger.info("Background auto-update monitor started (initial delay: 5m, interval: 30m)")
    }

    /// Perform a single background update cycle via `AutoUpdateController`.
    /// The controller sequences: check → download/stage (while serving) →
    /// drain → commit → restart. All side effects below are actor-isolated so
    /// the phase transitions, staged-bundle handoff, and drain bookkeeping
    /// stay race-free.
    ///
    /// Also the target of the coordinator-triggered check on
    /// `runtime_status{verified:false}` (`ProviderLoop+Serve.swift`, gated by
    /// `RuntimeOutdatedUpdateTrigger`); the cross-process lease
    /// `claimUpdateStart` takes still makes concurrent callers single-flight.
    ///
    /// The three trailing parameters are test seams. Production passes none
    /// of them: the updater then targets the running install, the launch
    /// baseline comes from launchd, and the restart is the real launchd one.
    @discardableResult
    internal func performAutoUpdateCheck(
        coordinatorURL: String,
        updater injectedUpdater: SelfUpdater? = nil,
        launchSnapshot: @escaping @Sendable () -> ProviderLaunchSnapshot? = { LaunchAgent.launchSnapshot() },
        restart: @escaping @Sendable () throws -> Void = { try ProcessLifecycle.restartAfterUpdate() },
        pairFollows: @escaping @Sendable () -> Bool = { ProviderLoop.askPairToFollowSingleMacUpdate() }
    ) async -> AutoUpdateController.Outcome {
        let updater = injectedUpdater ?? SelfUpdater(coordinatorBaseURL: coordinatorURL)
        let me = self
        let logger = self.logger
        let jitterMaxSeconds = loopConfig.config.provider.updateJitterSeconds

        let deps = AutoUpdateController.Dependencies(
            claimStart: { await me.claimUpdateStart(updater: updater) },
            resumeServing: { await me.resumeServingAfterUpdate() },
            check: {
                guard let session = await me.activeUpdateSession() else {
                    return .checkFailed(.init(.thisMac, "cross-process update lease was lost"))
                }
                return await updater.checkForUpdate(session: session)
            },
            downloadVerifyStage: { release in
                await me.stageUpdateBundle(release: release, updater: updater)
            },
            // Rollover jitter: random 0..update_jitter_seconds sleep between
            // stage and drain so a fleet never restarts (and goes cold) in
            // unison. Background auto-update only — the manual `darkbloom
            // update` command and the startup update check bypass this
            // controller entirely and stay immediate.
            waitBeforeInstall: {
                let delay = UpdateJitter.delay(maxSeconds: jitterMaxSeconds)
                guard delay > .zero else { return }
                let secs = Double(delay.components.seconds)
                    + Double(delay.components.attoseconds) / 1e18
                logger.info(
                    "Auto-update: bundle staged; waiting \(String(format: "%.0f", secs))s rollover jitter before draining (update_jitter_seconds=\(jitterMaxSeconds))")
                try? await taskSleep( delay)
            },
            beginDraining: { await me.beginUpdateDraining() },
            waitForDrain: { timeout in await me.waitForSafeDisconnect(timeout: timeout, reason: "auto-update") },
            commitInstall: {
                guard await me.stopAppAttestWorkerForUpdateAndWait() else {
                    return .failed("App Attest worker has not exited; update postponed")
                }
                return await me.commitStagedUpdateBundle(updater: updater)
            },
            prepareInstalledRestart: {
                // Also covers restartRequired, which intentionally skips commit.
                guard await me.stopAppAttestWorkerForUpdateAndWait() else {
                    return .failed("App Attest worker has not exited; restart postponed")
                }
                return await me.prepareInstalledCandidateRestart(
                    updater: updater, baseline: launchSnapshot)
            },
            restart: {
                // On a Mac whose pair runs here, the pair follows this install instead of staying split.
                if pairFollows() { logger.info("Auto-update: this Mac's pair runs here; asked its cluster service to restart into the release with the other Mac") }
                try await me.restartAfterAutoUpdate(restart)
            },
            restartDidFail: {
                try? updater.cancelPendingCandidateAttempt(
                    operation: "background-restart-failure")
            },
            log: { logger.info("\($0)") },
            step: { logger.notice(Self.autoUpdateNotice($0)) }
        )

        let controller = AutoUpdateController(deps: deps, drainTimeout: Self.updateDrainTimeout)
        let outcome = await controller.run()
        switch outcome {
        case .alreadyRunning:
            logger.info("Auto-update: cycle already in progress; skipping this tick")
        case .drainTimedOut:
            logger.warning("Auto-update deferred: drain deadline reached; no requests cancelled and no restart issued")
        case .cancelled:
            logger.info("Auto-update: cycle cancelled; restart withheld")
        case .upToDate:
            logger.info("Auto-update: already running latest version")
        case .quarantined(let version):
            logger.warning("Auto-update: v\(version) is quarantined on this Mac")
        case .checkFailed(let reason):
            logger.warning("Auto-update: check failed: \(reason)")
        case .stageFailed(let reason):
            logger.warning("Auto-update: download/stage failed: \(reason)")
        case .commitFailed(let reason):
            logger.warning("Auto-update: staged install failed: \(reason)")
        case .restarted(let from, let to, let drained):
            logger.info("Auto-update: restarting v\(from) -> v\(to) (drained=\(drained))")
        case .restartFailed(let reason):
            logger.warning("Auto-update: restart failed: \(reason)")
        }
        return outcome
    }

    /// The line `darkbloom logs` keeps for a step of a single Mac's update cycle: fixed public text at a level unified
    /// logging keeps on disk. The versions and reasons stay in the private progress lines beside it.
    static func autoUpdateNotice(_ step: AutoUpdateController.Step) -> ProviderOperationalMessage {
        switch step {
        case .available: .autoUpdateAvailable
        case .installedNotRunning: .autoUpdateInstalledNotRunning
        case .staged: .autoUpdateStaged
        case .restarting: .autoUpdateRestarting
        case .deferred: .autoUpdateDeferred
        case .quarantined: .autoUpdateQuarantined
        case .checkFailed: .autoUpdateCheckFailed
        case .stageFailed: .autoUpdateStageFailed
        case .installFailed: .autoUpdateInstallFailed
        case .restartFailed: .autoUpdateRestartFailed
        }
    }

    /// `ClusterPairUpdate.askPairToFollow` with this Mac's actual pair state and its cluster service's request path.
    static func askPairToFollowSingleMacUpdate() -> Bool {
        guard let directory = try? ClusterService.paths().lock.deletingLastPathComponent() else { return false }
        return ClusterPairUpdate.askPairToFollow(pairServes: ClusterService.pairServesHere(),
            localOnly: ClusterService.publishedLive()?.localOnly == true,
            requestPath: ClusterServiceAgent.updateRequestPath(serviceDirectory: directory), now: Date().timeIntervalSince1970)
    }

    /// Coordinator event-path entry point for `.runtimeOutdated`: records the
    /// mismatch, then consults the trigger for an immediate, tracked update
    /// check.
    internal func handleRuntimeOutdatedEvent(mismatches: [RuntimeMismatch]) {
        recordRuntimeOutdated(mismatches: mismatches)
        triggerRuntimeOutdatedUpdateCheckIfDue()
    }

    /// Immediate update check triggered by `runtime_status{verified:false}`
    /// (`handleRuntimeOutdatedEvent`, `ProviderLoop+Serve.swift`'s
    /// `.runtimeOutdated` case). A still-tracked `runtimeOutdatedUpdateTask`
    /// short-circuits this before the trigger is consulted or the spacing
    /// clock is stamped, so a second trigger while the first check is still
    /// outstanding neither starts a second task nor re-stamps
    /// `lastRuntimeUpdateCheckAt`; the started task clears its own tracked
    /// handle on exit, identity-checked against `runtimeOutdatedUpdateTaskID`
    /// so a handle a teardown site already cancelled and cleared is never
    /// clobbered. Otherwise gated by `RuntimeOutdatedUpdateTrigger` -- the
    /// same `auto_update`/`DARKBLOOM_NO_UPDATE_CHECK` opt-outs as the
    /// background poll, plus a 10-minute minimum spacing since the
    /// coordinator re-sends this status on every ~5-minute attestation
    /// challenge while unverified. Never blocks the coordinator event loop:
    /// fires `performAutoUpdateCheck` as a TRACKED task
    /// (`runtimeOutdatedUpdateTask`) so stop/shutdown can cancel it alongside
    /// `autoUpdateTask`. Its existing cross-process lease
    /// (`claimUpdateStart`) keeps this and the 30-minute poll single-flight.
    /// Does not touch `autoUpdateTask` or its interval.
    internal func triggerRuntimeOutdatedUpdateCheckIfDue() {
        guard runtimeOutdatedUpdateTask == nil else { return }
        let now = Date().timeIntervalSince1970
        guard RuntimeOutdatedUpdateTrigger.shouldCheck(
            autoUpdateEnabled: loopConfig.config.provider.autoUpdate,
            envDisabled: ProcessInfo.processInfo.environment["DARKBLOOM_NO_UPDATE_CHECK"] != nil,
            lastCheckAt: lastRuntimeUpdateCheckAt,
            now: now
        ) else { return }
        lastRuntimeUpdateCheckAt = now
        let coordinatorURL = loopConfig.coordinatorURL
        let me = self
        let taskToken = UUID()
        runtimeOutdatedUpdateTaskID = taskToken
        runtimeOutdatedUpdateTask = Task {
            await me.performAutoUpdateCheck(coordinatorURL: coordinatorURL)
            await me.clearRuntimeOutdatedUpdateTaskIfCurrent(taskID: taskToken)
        }
    }

    /// Clears the tracked handle once its task body finishes, only when
    /// `taskID` still matches `runtimeOutdatedUpdateTaskID`: a handle a
    /// teardown site (`ProviderLoop+Serve.swift`, `performLifecycleDrain`)
    /// already cancelled and cleared is left untouched instead of being
    /// clobbered by the finishing task.
    private func clearRuntimeOutdatedUpdateTaskIfCurrent(taskID: UUID) {
        guard runtimeOutdatedUpdateTaskID == taskID else { return }
        runtimeOutdatedUpdateTask = nil
        runtimeOutdatedUpdateTaskID = nil
    }

    // MARK: - Auto-Update Phase Transitions

    /// Atomically claim the update cycle. Returns `false` if a cycle is already
    /// underway (re-entrancy guard for overlapping monitor ticks). On `true`,
    /// enter the `.installing` phase — still serving while the new bundle
    /// downloads and stages. The App Attest stall restart claims the same lease.
    internal func claimUpdateStart(updater: SelfUpdater) -> Bool {
        guard updatePhase == .idle, modelSwitchTask == nil, !servingDrain.refusing, !isShuttingDown else { return false }
        do {
            let session = try updater.beginUpdateSession(
                operation: "background-auto-update",
                timeout: 0
            )
            try session.recover()
            updateSession = session
        } catch {
            logger.info("Auto-update: cross-process lease unavailable: \(error)")
            return false
        }
        updatePhase = .installing
        return true
    }

    private func activeUpdateSession() -> SelfUpdater.UpdateSession? {
        updateSession
    }

    /// Return to normal serving after an update cycle that did not restart
    /// (up-to-date, check/stage/commit failure, or restart failure): reopen
    /// admission, drop any staged-but-uncommitted bundle, and replay the
    /// desired-models state that was deferred during the drain so the
    /// provider converges back onto the coordinator's current desired set.
    internal func resumeServingAfterUpdate() async {
        updatePhase = .idle
        // Quote path mirror (routing v2): quotes may admit again.
        resumeAfterUpdateDrain()
        await resumeAppAttestWorkerAfterUpdate()
        localResponseTracker.setAccepting(!servingDrain.refusing && !isShuttingDown)
        state.refusingNewWork = servingDrain.refusing || isReconnectingAfterRetirement || isShuttingDown || autopilotCommand != nil
        // Announce the un-drain NOW: the coordinator ages its drain mark on a
        // TTL, so a prompt `serving`/`idle` heartbeat ends the routing
        // blackout instead of leaving it to the next 5 s baseline tick.
        if let client = coordinatorClient {
            Task { await client.sendEventHeartbeat() }
        }

        if let staged = stagedUpdateBundle {
            stagedUpdateBundle = nil
            staged.discard()
        }
        updateSession?.release()
        updateSession = nil

        // A lifecycle-owned drain cannot replay model work after a cancelled update.
        guard !servingDrain.refusing else { return }
        lifecycleStatus = .init()
        // An owner pause that goes on replays it when it ends.
        if !ownerPausesPublic, let entries = deferredDesiredModels {
            deferredDesiredModels = nil
            if let send = outboundSend {
                logger.info("Replaying desired_models deferred during update drain (\(entries.count) entr(ies))")
                await reconcileDesiredModels(entries, send: send)
            }
        }
    }

    /// Enter the `.draining` phase: new requests are refused (503 reroute /
    /// local queue-full) while in-flight work finishes ahead of the commit +
    /// hot-swap.
    internal func beginUpdateDraining(deadlineMs: Int64? = nil) {
        updatePhase = .draining
        let drainDeadline = deadlineMs ?? Int64(
            (Date().timeIntervalSince1970 + Double(Self.updateDrainTimeout.components.seconds)) * 1000)
        beginServingDrain(owner: .update, deadlineMs: drainDeadline)
        // Quote path mirror (routing v2): while draining, capacity quotes
        // refuse with `slot_state` exactly like the live admission gate.
        state.refusingNewWork = true
        // Tell the coordinator NOW (heartbeat `status: draining`) instead of
        // letting it discover the drain one 503 bounce at a time until the
        // next baseline heartbeat. The flag above is set before the send, so
        // the frame carries the draining status.
        if let client = coordinatorClient {
            Task { await client.sendEventHeartbeat() }
        }
    }

    /// Download, verify, and stage the release bundle while still serving.
    /// Nothing under the live layout is touched; the staged bundle waits for
    /// the post-drain commit.
    private func stageUpdateBundle(
        release: ReleaseInfo,
        updater: SelfUpdater
    ) async -> AutoUpdateController.StepOutcome {
        switch await updater.downloadAndVerify(release: release) {
        case .failure(let error):
            return .failed("\(error)")
        case .success(let tempFile):
            defer { try? FileManager.default.removeItem(at: tempFile) }
            guard let session = updateSession else {
                return .failed("cross-process update lease was lost before staging")
            }
            switch updater.stageBundle(
                from: tempFile,
                release: release,
                session: session
            ) {
            case .success(let staged):
                stagedUpdateBundle = staged
                return .completed
            case .failure(let error):
                return .failed("\(error)")
            }
        }
    }

    /// Swap the staged bundle into the live layout. Runs strictly after the
    /// drain: admission is closed and accepted work plus terminal delivery
    /// have finished, so no request can observe the swap window.
    private func commitStagedUpdateBundle(updater: SelfUpdater) -> AutoUpdateController.StepOutcome {
        // Retirement suspends the caller. Re-check at the synchronous mutation
        // boundary before consuming the stage or touching the installed layout.
        guard !Task.isCancelled, ownsUpdateDrain else {
            return .failed("update cancelled or drain ownership lost before commit")
        }
        guard let staged = stagedUpdateBundle else {
            return .failed("no staged update bundle to install")
        }
        guard let session = updateSession else {
            return .failed("cross-process update lease was lost before commit")
        }
        stagedUpdateBundle = nil
        let result = updater.commitStagedBundle(staged, session: session)
        switch result {
        case .success:
            return .completed
        case .failure(let error):
            return .failed("\(error)")
        }
    }

    /// Arms an installed-but-not-running candidate (no-op without one) and
    /// releases the lease before any launchd restart, update or App Attest stall.
    internal func prepareInstalledCandidateRestart(
        updater: SelfUpdater,
        baseline: @Sendable () -> ProviderLaunchSnapshot? = { LaunchAgent.launchSnapshot() }
    ) -> AutoUpdateController.StepOutcome {
        guard let session = updateSession else {
            return .failed("cross-process update lease was lost before candidate restart")
        }
        guard !Task.isCancelled, ownsUpdateDrain else {
            return .failed("update cancelled or drain ownership lost before candidate restart")
        }
        do {
            try updater.prepareCandidateLaunch(
                session: session,
                baseline: baseline()
            )
            session.release()
            updateSession = nil
            return .completed
        } catch {
            return .failed("\(error)")
        }
    }

    private var ownsUpdateDrain: Bool {
        !isShuttingDown && updatePhase == .draining && servingDrain.owner == .update
    }

    /// The controller resumes outside this actor after preparation. Do not let
    /// that executor hop turn a lifecycle takeover into permission to restart.
    private func restartAfterAutoUpdate(_ restart: @Sendable () throws -> Void) throws {
        try Task.checkCancellation()
        guard ownsUpdateDrain, appAttestWorkerStopReason == .update else { throw CancellationError() }
        try restart()
    }

}
