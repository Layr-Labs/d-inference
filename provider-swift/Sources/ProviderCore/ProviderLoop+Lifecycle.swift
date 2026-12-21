import Foundation

extension ProviderLoop {
    internal func beginServingDrain(owner: ProviderDrain.Owner, deadlineMs: Int64? = nil) {
        servingDrain.begin(owner)
        // Before registration there is no event reader to wake the startup
        // gate. Stop its driver and release the wait as soon as draining owns
        // admission; the serve task performs slot teardown before returning.
        startupPreloadTask?.cancel()
        startupPreloadGateWaiter?.cancel()
        // An add-on hold reports through its own daemon-state record.
        if servingDrain.owner != .lifecycle && servingDrain.owner != .addonHold {
            lifecycleStatus = .init(outcome: .draining, remaining: lifecycleRemaining)
        }
        localResponseTracker.setAccepting(false)
        state.refusingNewWork = true
        // A pair leader's waiting local requests hear the drain now.
        wakeClusterPairLocalWaiters()
        publishPressureDrainState(deadlineMs: deadlineMs)
    }

    internal var lifecycleRemaining: Int {
        coordinatorRequestsInFlight + max(localReservations.totalInFlight, localResponseTracker.activeCount)
    }

    /// Darkbloom (coordinator) requests accepted and not yet finished. One
    /// the coordinator cancelled counts for `orphanedRequestGrace` more: its
    /// task was cancelled at once, and a task that ends sends its terminal
    /// within that. After it nobody waits for its answer, so a drain stops
    /// counting it even if its task never ends; `hasInflightWork` still does,
    /// and a native owner still retires only after its consumers.
    internal var coordinatorRequestsInFlight: Int {
        let now = ContinuousClock.now
        let accepted = acceptedLifecycleRequests.filter { id in
            coordinatorCancelledAt[id].map { now - $0 < orphanedRequestGrace } ?? true
        }
        return Set(requestToModel.keys.filter { !$0.hasPrefix(Self.engineV2RecoveryPinPrefix) })
            .union(inflightTasks.keys).union(accepted).count
    }

    /// Unstructured ownership is intentional: interrupting the CLI, a schedule
    /// task, or the AppKit callback must not cancel accepted inference.
    public func drainForLifecycle(request: ProviderDrainRequest) async -> ProviderDrainStatus {
        // Graceful admission drain must not revoke accepted/bound requests
        // that have not submitted yet. Force is destructive: close its native
        // generation before even awaiting a previous drain controller.
        if request.force { closeNativeMiMoLifecycle() }
        while let task = lifecycleDrainTask {
            if lifecycleDrainRequestID == request.id { return await task.value }
            let previousID = lifecycleDrainRequestID
            task.cancel()
            _ = await task.value
            if lifecycleDrainRequestID == previousID { lifecycleDrainTask = nil }
        }
        let task = Task { await self.performLifecycleDrain(request: request) }
        lifecycleDrainRequestID = request.id
        lifecycleDrainTask = task
        let result = await task.value
        if lifecycleDrainRequestID == request.id { lifecycleDrainTask = nil }
        return result
    }

    private func performLifecycleDrain(request: ProviderDrainRequest) async -> ProviderDrainStatus {
        let drainDeadlineMs = Int64((Date().timeIntervalSince1970 + Double(request.timeoutSeconds)) * 1000)
        beginServingDrain(owner: .lifecycle, deadlineMs: drainDeadlineMs)
        pendingRetirementReconnect?.cancel()
        pendingRetirementReconnect = nil
        // Stop/signal preempts read-only validation, but inventory transactions
        // must settle before the final lifecycle barrier.
        await cancelModelSwitchAndWait()
        let deadline = ContinuousClock.now.advanced(by: .seconds(request.timeoutSeconds))
        lifecycleStatus = ProviderDrainStatus(requestID: request.id, outcome: .draining,
            remaining: lifecycleRemaining, deadline: Date().timeIntervalSince1970 + Double(request.timeoutSeconds))
        publishLifecycleStatus()

        // A signal may overlap staging or an update drain. Cancel its driver;
        // the controller's cancellation fences prevent commit/restart and its
        // resume hook cannot reopen lifecycle-owned admission.
        let update = autoUpdateTask
        autoUpdateTask = nil
        update?.cancel()
        let runtimeOutdatedUpdate = runtimeOutdatedUpdateTask
        runtimeOutdatedUpdateTask = nil
        runtimeOutdatedUpdate?.cancel()
        if let client = coordinatorClient {
            await client.sendEventHeartbeat()
            if !request.force && request.timeoutSeconds > 0 {
                let notice = pressureDrainNoticeArguments()
                _ = await client.acknowledgeDrain(
                    timeout: .seconds(min(10, request.timeoutSeconds)),
                    reason: notice?.reason,
                    deadlineMs: notice?.deadlineMs)
            }
        }

        if request.force {
            isShuttingDown = true
            await cancelAllInflight(cause: .stoppedOnThisMac)
            stopLocalEndpoint()
        }
        let finishDeadline = request.force ? ContinuousClock.now.advanced(by: .seconds(5)) : deadline
        while lifecycleRemaining > 0 && !Task.isCancelled && ContinuousClock.now < finishDeadline {
            lifecycleStatus.remaining = lifecycleRemaining
            publishLifecycleStatus()
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        // A non-forced timeout must not truncate accepted native requests.
        var nativeOwnersDrained = request.force || lifecycleRemaining == 0
            ? await drainNativeMiMoOwners() : false
        var nativeFaultEndsProcess = !request.force && !nativeOwnersDrained && nativeMiMoRetainedFaultAlone()
        // After served requests, the first attempt to retire an idle owner only
        // starts joining their finished consumers; a later attempt completes
        // it. With nothing left in flight, retry within the graceful deadline
        // rather than reporting a timeout.
        while !request.force, !nativeOwnersDrained, !nativeFaultEndsProcess, lifecycleRemaining == 0,
              !Task.isCancelled, ContinuousClock.now < finishDeadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
            nativeOwnersDrained = await drainNativeMiMoOwners()
            nativeFaultEndsProcess = !nativeOwnersDrained && nativeMiMoRetainedFaultAlone()
        }

        // Do not claim success just because the engine finished: the FIFO
        // coordinator acknowledgement follows all terminal/usage messages.
        var acknowledged = false
        if !Task.isCancelled, lifecycleRemaining == 0, let client = coordinatorClient, ContinuousClock.now < finishDeadline {
            let notice = pressureDrainNoticeArguments()
            acknowledged = await client.acknowledgeDrain(
                timeout: ContinuousClock.now.duration(to: finishDeadline),
                reason: notice?.reason,
                deadlineMs: notice?.deadlineMs)
        }
        // Without a registered session there is no coordinator to acknowledge:
        // a disconnect already cancelled accepted work and outbound messages
        // are never carried to a later connection. Waiting would leave a
        // provider whose reconnect keeps failing unable to stop gracefully.
        var coordinatorSettled = acknowledged || coordinatorClient == nil
        if !coordinatorSettled, !Task.isCancelled, let client = coordinatorClient {
            coordinatorSettled = await !client.hasRegisteredConnection()
        }
        lifecycleStatus.remaining = lifecycleRemaining
        lifecycleStatus.coordinatorAcknowledged = acknowledged
        let workerRetired = await stopAppAttestWorkerAndWait()
        if !workerRetired {
            lifecycleStatus.outcome = .timedOut
        } else if request.force {
            lifecycleStatus.outcome = .forced
            servingDrain.drained()
        } else if (nativeOwnersDrained || (nativeFaultEndsProcess && nativeMiMoRetainedFaultAlone())),
                  lifecycleRemaining == 0, coordinatorSettled {
            lifecycleStatus.outcome = .drained
            servingDrain.drained()
        } else {
            // Recoverable and still draining. Repeating stop/restart grants a
            // new deadline; only an explicit --force permits truncation.
            lifecycleStatus.outcome = .timedOut
        }
        publishLifecycleStatus()
        return lifecycleStatus
    }

    internal func publishLifecycleStatus() {
        if let identity = ProcessIdentity.current() {
            try? LifecycleMailbox(identity: identity, directory: (daemonStateFileOverride ?? DaemonStateFile.path()).deletingLastPathComponent().appendingPathComponent("lifecycle")).writeStatus(lifecycleStatus)
        }
        writeDaemonState()
        if lastLifecycleTelemetry != lifecycleStatus {
            lastLifecycleTelemetry = lifecycleStatus
            ProviderDrainTelemetry.emit(lifecycleStatus)
        }
    }

    internal func startLifecycleMonitor() {
        guard lifecycleMonitorTask == nil, let identity = ProcessIdentity.current() else { return }
        let mailbox = LifecycleMailbox(identity: identity, directory: (daemonStateFileOverride ?? DaemonStateFile.path()).deletingLastPathComponent().appendingPathComponent("lifecycle"))
        lifecycleMonitorTask = Task { [weak self] in
            var handled: String?
            while !Task.isCancelled {
                if let request = mailbox.readRequest(), request.id != handled,
                   request.isValid(for: identity) {
                    handled = request.id
                    Task { await self?.handleLifecycleCommand(request) }
                }
                _ = await self?.acceptPendingModelSwitch(from: mailbox)
                _ = await self?.acceptPendingAddonControl(from: mailbox)
                await self?.acceptPendingClusterUpdateDrain(from: mailbox)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    internal func acceptPendingModelSwitch(from mailbox: LifecycleMailbox) -> Task<ProviderModelSwitchStatus, Never>? {
        guard let request = mailbox.claimSwitchRequest(), request.isValid(for: mailbox.identity) else { return nil }
        return Task { await self.switchModels(request: request) }
    }

    private func handleLifecycleCommand(_ request: ProviderDrainRequest) async {
        lifecycleCommandReceived = true
        _ = await drainForLifecycle(request: request)
    }

    public func lifecycleIsCommandDriven() -> Bool { lifecycleCommandReceived }

    /// OS termination and schedule cancellation use the same admission/drain
    /// path. Neither cancels the event reader or closes the socket first.
    /// A stopped cluster member serves nothing but its pair slot. With nothing
    /// in flight, a drain that timed out only on the coordinator's
    /// acknowledgement (its control connection was replaced meanwhile, as when
    /// the pair's leader left at the same moment) must not keep the member
    /// running after its stop signal: the stream ends, the slot retires.
    internal func shutdownStoppedClusterMember() async {
        guard isClusterMember, lifecycleRemaining == 0, await drainNativeMiMoOwners() else { return }
        await releaseClusterMemberSessionBeforeClose()
        await coordinatorClient?.shutdown()
    }

    public func drainAndShutdown(timeoutSeconds: Int = 600) async -> Bool {
        await drainAndShutdown(timeoutSeconds: timeoutSeconds,
            beforeAwaitingExistingControllerForTesting: nil)
    }

    /// Internal observer only; the public caller always supplies nil. The
    /// callback cannot suspend, throw, substitute a result or own the controller.
    internal func drainAndShutdown(
        timeoutSeconds: Int,
        beforeAwaitingExistingControllerForTesting: (@Sendable (String?) -> Void)?
    ) async -> Bool {
        if servingDrain.phase == .drained {
            let nativeOwnersDrained = await drainNativeMiMoOwners()
            let retainedFaultExitAllowed = lifecycleStatus.outcome == .drained && !nativeOwnersDrained && nativeMiMoRetainedFaultAlone()
            guard nativeOwnersDrained || retainedFaultExitAllowed else { return false }
            guard await stopAppAttestWorkerAndWait() else { return false }
            if coordinatorEventLoopStarted {
                await releaseClusterMemberSessionBeforeClose()
                await coordinatorClient?.shutdown()
            }
            else if !(await shutdownBeforeRegistration(allowingRetainedNativeFault: retainedFaultExitAllowed)) { return false }
            sepKeyManager?.teardown()
            return nativeOwnersDrained || nativeMiMoRetainedFaultAlone()
        }
        guard let identity = ProcessIdentity.current() else { return false }
        let result: ProviderDrainStatus
        if let task = lifecycleDrainTask {
            if !nativeMiMoLoads.isEmpty {
                beforeAwaitingExistingControllerForTesting?(lifecycleDrainRequestID)
            }
            result = await task.value
        }
        else { result = await drainForLifecycle(request: ProviderDrainRequest(target: identity, timeoutSeconds: timeoutSeconds)) }
        guard result.outcome == .drained || result.outcome == .forced else { return false }
        // Forced means truncation was requested, not native completion. Match
        // the already-drained path: retain pending/faulted owners and refuse
        // shutdown success until their actual transaction retirement finishes.
        let nativeOwnersDrained = await drainNativeMiMoOwners()
        let retainedFaultExitAllowed = lifecycleStatus.outcome == .drained && !nativeOwnersDrained && nativeMiMoRetainedFaultAlone()
        guard nativeOwnersDrained || retainedFaultExitAllowed else { return false }
        guard await stopAppAttestWorkerAndWait() else { return false }
        if coordinatorEventLoopStarted {
            await releaseClusterMemberSessionBeforeClose()
            await coordinatorClient?.shutdown()
        }
        else if !(await shutdownBeforeRegistration(allowingRetainedNativeFault: retainedFaultExitAllowed)) { return false }
        sepKeyManager?.teardown()
        return nativeOwnersDrained || nativeMiMoRetainedFaultAlone()
    }
}
