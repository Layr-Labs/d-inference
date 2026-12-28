/// ProviderLoop -- boot-time model preload + registration readiness gate.
///
/// Fixes the v0.6.30-class cold-restart failure mode: the provider used to
/// register (and attract routing) immediately after a release restart with
/// NOTHING loaded, so the first requests paid the full multi-GB weight load
/// and engine build inside a live request — and at a fleet rollover every box
/// was cold at once (first_chunk_timeout storm).
///
/// Now `run()` calls `runStartupPreloadGate()` BEFORE the coordinator client
/// is created: the previously-served (or operator-configured) model set, plus
/// newly selected models, is
/// loaded via the normal `ensureModelLoaded` path (weights + EngineV2 bridge),
/// optionally followed by a 1-token greedy
/// decode through the real serving path so Metal JIT, compiled buckets, and
/// the chat-template render are warm before the first routed request.
///
/// **Readiness vs availability tradeoff.** Registration is deferred only up
/// to `startup_preload_timeout_secs` (default 120s). If a load exceeds it,
/// the provider registers anyway — a lone provider for a model must still
/// serve it cold, and the existing lazy-load path is unchanged as the
/// fallback — while the remaining preloads continue in the background. The
/// heartbeat's `warm_models` field (which the coordinator's warm-model bonus
/// scores) stays truthful throughout: it is derived from live slots only, so
/// a still-loading model is never advertised as warm.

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

    /// How the startup preload gate resolved (logged; asserted in tests).
    internal enum StartupPreloadGateOutcome: Sendable, Equatable {
        /// `startup_preload = false`.
        case disabled
        /// Nothing to preload (no configured, previously-served or selected
        /// model) — legacy register-immediately timing.
        case nothingToPreload
        /// Preload finished within the timeout — registering fully warm.
        case warm
        /// Timeout hit — registering now; loads continue in the background.
        case timedOut
        /// The serving task was cancelled (for example, a scheduled window
        /// closed) — the preload driver is cancelled and registration stops.
        case cancelled
    }

    /// Upper bound on one startup self-test decode so a wedged decode can
    /// never stall the whole preload driver (and with it every later model's
    /// warmup) indefinitely.
    internal static let startupSelfTestTimeout: Duration = .seconds(180)

    /// Cadence for refreshing the daemon-state liveness stamp while the startup
    /// preload gate defers registration. Comfortably under the daemon-state
    /// staleness window (90s) so a slow preload never reads as a wedged/down
    /// process to the crash-recovery watchdog.
    internal static let preloadLivenessRefreshInterval: Duration = .seconds(30)

    /// While the startup preload gate defers registration (up to
    /// `startup_preload_timeout_secs`, which an operator may raise well past the
    /// 90s daemon-state staleness window), keep refreshing the liveness stamp
    /// so the crash-recovery watchdog sees the slow-but-healthy candidate as
    /// alive — and does NOT take the down-grace restart path and charge a false
    /// failed start toward rollback/quarantine. The post-registration
    /// capacity-refresh loop takes over once the gate returns; the caller
    /// cancels this task then.
    internal func startPreloadLivenessRefresh() -> Task<Void, Never> {
        let me = self
        return Task.detached(priority: .utility) {
            while !Task.isCancelled {
                do {
                    try await taskSleep(Self.preloadLivenessRefreshInterval)
                } catch {
                    return  // cancelled
                }
                if Task.isCancelled { return }
                await me.writeDaemonState()
            }
        }
    }

    // MARK: - Loaded-model set persistence

    internal func loadedModelsFileURL() -> URL {
        loadedModelsFileOverride ?? LoadedModelsStore.path()
    }

    /// Persist the current loaded-model set. Called after every successful
    /// load and every NON-shutdown unload (idle timeout, eviction,
    /// retirement); the shutdown teardown skips it so a stop/update/restart
    /// remembers what was being served — that persisted set is the default
    /// startup preload plan. An add-on hold's unload is temporary too: while
    /// any hold is active the plan on disk stays, whichever retirement path
    /// (generic, native MiMo, Nemotron Super) removed the slot.
    internal func persistLoadedModelSet() {
        // Inert until run() (or the test seam) enables it: a ProviderLoop
        // that never serves — every unit test exercising load/unload — must
        // not write the operator's real loaded-models file.
        guard loadedModelsPersistenceEnabled, !addonHoldActive else { return }
        let loaded = modelSlots.keys.filter { !modelsUnloading.contains($0) }.sorted()
        LoadedModelsStore.write(loaded, to: loadedModelsFileURL())
        pruneAutopilotPlacementEntries(resident: Set(loaded))
    }

    // MARK: - Preload plan

    /// Build the ordered startup preload plan:
    ///   * `preload_models` non-empty → that list, in operator order;
    ///   * otherwise → the persisted previously-served set, biggest first
    ///     (the largest model loads while memory is emptiest; the managed
    ///     Super slot by its planned configuration's requirement);
    ///   * append newly selected models so a fresh start warms them without
    ///     waiting for their first request, regardless of idle-unload policy.
    /// Enrollment expands advertised inventory, not implicit warmup preferences:
    /// retain the saved enabled-model selection and prioritize its model pin.
    /// Ids not in the advertised set are skipped with a WARN. Retain every
    /// candidate so a later small model can fill a slot when an earlier load
    /// is skipped or fails; the driver checks the live slot cap before each.
    internal func startupPreloadPlan() -> [StartupPreloader.Candidate] {
        let backend = loopConfig.config.backend
        var ids: [String]
        if !backend.preloadModels.isEmpty {
            ids = backend.preloadModels
        } else {
            ids = LoadedModelsStore.read(from: loadedModelsFileURL()).sorted {
                plannedLoadGb($0) > plannedLoadGb($1)
            }
            ids.append(contentsOf: loopConfig.models.map(\.id))
            if autopilotConsented {
                if !backend.enabledModels.isEmpty {
                    let enabled = Set(backend.enabledModels)
                    ids.removeAll { !enabled.contains($0) }
                }
                if let pin = backend.model, !pin.isEmpty { ids.insert(pin, at: 0) }
            }
        }

        // A model Autopilot keeps off this Mac waits for its exclusion to end
        // (`ProviderLoop+AutopilotExclusions`); the operator's own lists win.
        ids.removeAll { autopilotExcludes($0) }

        var seen = Set<String>()
        var plan: [StartupPreloader.Candidate] = []
        for id in ids {
            guard seen.insert(id).inserted else { continue }
            guard let info = advertisedModels[id] else {
                logger.warning("Startup preload: '\(id)' is not in the advertised model set — skipping")
                continue
            }
            plan.append(
                StartupPreloader.Candidate(
                    modelId: id,
                    requiredGb: ModelLoadAdmission.requiredToLoadGb(
                        weightsGb: info.estimatedMemoryGb,
                        headroomGb: loadHeadroomGb)))
        }
        // Autopilot's kept placements load LAST, into the room the operator's
        // own models leave (`ProviderLoop+AutopilotRelaunch`); none is kept
        // when the operator lists `preload_models`.
        plan.removeAll { autopilotRelaunchKept.contains($0.modelId) }
        for id in autopilotRelaunchKept {
            guard let info = advertisedModels[id] else { continue }
            plan.append(
                StartupPreloader.Candidate(
                    modelId: id,
                    requiredGb: ModelLoadAdmission.requiredToLoadGb(
                        weightsGb: info.estimatedMemoryGb,
                        headroomGb: loadHeadroomGb)))
        }
        return plan
    }

    /// The LIVE preload requirement for a candidate: measured-or-padded
    /// weights plus the CURRENT serving-set headroom. Consulted at each
    /// preloader admission step because a fail-closed retirement earlier in
    /// the run can relax the floor the plan-time figure captured. The managed
    /// Super slot's comes from its own LOAD gate
    /// (`nemotronSuperPreloadRequiredGb`). nil when the id left the
    /// advertised set (the preloader then keeps its planned figure; the load
    /// itself re-guards).
    internal func livePreloadRequiredGb(_ modelId: String) async -> Double? {
        guard let info = advertisedModels[modelId] else { return nil }
        if isNemotronSuperIdentity(modelId) {
            return nemotronSuperPreloadRequiredGb(info, freeGb: await startupPreloadFreeMemoryGb())
        }
        return ModelLoadAdmission.requiredToLoadGb(
            weightsGb: info.estimatedMemoryGb,
            headroomGb: loadHeadroomGb)
    }

    /// A persisted model's size for the biggest-first order: the scanner's
    /// estimate, or for the managed Super slot its widest configuration's
    /// requirement, which the emptiest memory serves.
    private func plannedLoadGb(_ modelId: String) -> Double {
        guard let info = advertisedModels[modelId] else { return 0 }
        guard isNemotronSuperIdentity(modelId), let widest = nemotronSuperLoadRequirements(info).first
        else { return info.estimatedMemoryGb }
        return Double(widest) / 1_073_741_824
    }

    // MARK: - Readiness gate

    /// Preload the startup plan, deferring the caller (registration) up to
    /// `startup_preload_timeout_secs`. On timeout the driver keeps running in
    /// the background (`startupPreloadTask`); shutdown cancels it.
    @discardableResult
    internal func runStartupPreloadGate() async -> StartupPreloadGateOutcome {
        // Loads that go on after the timeout still take their reads.
        var loadsGoOn = false
        defer {
            if !loadsGoOn {
                startupReadOnce?.end()
                earlyKernelList.end()
            }
        }
        if servingDrain.owner == .addonHold {
            logger.info("Startup preload skipped: an add-on holds this Mac; models load after it releases")
        }
        guard !Task.isCancelled, !servingDrain.refusing else { return .cancelled }
        let backend = loopConfig.config.backend
        guard backend.startupPreload else {
            logger.info("Startup preload disabled (startup_preload=false)")
            return .disabled
        }
        prepareAutopilotRelaunch()
        let plan = startupPreloadPlan()
        guard !plan.isEmpty else {
            logger.info("Startup preload: nothing to preload — registering immediately")
            return .nothingToPreload
        }
        startupPreloadPendingModels = plan.map(\.modelId)
        startupReadOnce?.keepOnly(startupPreloadPendingModels)
        writeDaemonState()

        let timeout = Duration.seconds(Int64(max(1, backend.startupPreloadTimeoutSecs)))
        logger.info(
            "Startup preload: \(plan.count) model(s) [\(plan.map(\.modelId).joined(separator: ", "))] — "
                + "deferring registration up to \(backend.startupPreloadTimeoutSecs)s")

        let me = self
        let log = logger
        let failClosed = backend.startupSelftestFailClosed
        var selfTestClosure: (@Sendable (String) async throws -> Duration)?
        if backend.startupSelftest {
            selfTestClosure = { modelId in try await me.startupPreloadSelfTest(modelId: modelId) }
        }
        let modelReads = startupModelReads
        let onSelfTestFailed: @Sendable (String, String) -> Void = { modelId, message in
            let send: @Sendable () -> Void = {
                TelemetryClient.shared.emit(
                    kind: .engineHealth,
                    severity: .warn,
                    message: "startup self-test decode failed",
                    fields: [
                        "model": .string(modelId),
                        "error": .string(message),
                        "fail_closed": .bool(failClosed),
                    ]
                )
            }
            if let modelReads { modelReads.report(send) } else { send() }
        }
        let deps = StartupPreloader.Dependencies(
            freeMemoryGb: { await me.startupPreloadFreeMemoryGb() },
            load: { modelId in try await me.startupPreloadLoad(modelId: modelId) },
            selfTest: selfTestClosure,
            shapeWarmup: { modelId in await me.startupPreloadShapeWarmup(modelId: modelId) },
            selfTestFailClosed: failClosed,
            retire: { modelId in await me.retireModelAfterFailedSelfTest(modelId: modelId) },
            onSelfTestFailed: onSelfTestFailed,
            log: { line in
                log.info("\(line)")
                Qwen4TruthfulListing.mirrorPreloadLine(line)
            },
            currentRequiredGb: { modelId in await me.livePreloadRequiredGb(modelId) },
            canLoadMore: { await me.startupPreloadCanLoadMore() },
            onCandidateStarted: { modelId in await me.markStartupPreloadReached(modelId) },
            onInsufficientMemory: { log.warning(.startupPreloadInsufficientMemory) },
            willLoad: { modelId, next in await me.startupPreloadWillLoad(modelId, next: next) },
            reclaimBeforeSkip: { await me.reclaimForStartupPreload() }
        )

        let preloader = StartupPreloader(deps: deps)
        let clock = ContinuousClock()
        let started = clock.now
        let driver = Task {
            let summary = await preloader.run(candidates: plan)
            await modelReads?.readTheRest()
            await me.startupReading.end()
            await me.startupReadOnce?.end()
            await me.earlyKernelList.end()
            await me.finishStartupPreload(summary: summary, elapsed: clock.now - started)
        }
        startupPreloadTask = driver

        let gateWaiter = OneShotBoolContinuation()
        startupPreloadGateWaiter = gateWaiter
        defer { startupPreloadGateWaiter = nil }
        let finishedInTime = await waitForPreloads(
            [driver], timeout: timeout, returnOnCancellation: true,
            wake: gateWaiter)
        if Task.isCancelled || servingDrain.refusing {
            driver.cancel()
            logger.info("Startup preload gate: serving stopped — cancelling before registration")
            return .cancelled
        }
        if finishedInTime {
            logger.info(
                "Startup preload gate: warm after \(StartupPreloader.secs(clock.now - started)) — registering")
            return .warm
        }
        logger.warning(
            "Startup preload gate: exceeded \(backend.startupPreloadTimeoutSecs)s — registering now; "
                + "remaining loads continue in the background (cold requests use the lazy-load path)")
        loadsGoOn = true
        return .timedOut
    }

    /// Driver epilogue: log the summary and clear the task handle. Runs on the
    /// actor whether the gate was still waiting or had already timed out.
    private func finishStartupPreload(summary: StartupPreloader.Summary, elapsed: Duration) async {
        startupPreloadPendingModels = []
        var parts = ["loaded=\(summary.loaded.count)"]
        if !summary.skippedInsufficientMemory.isEmpty {
            parts.append("skipped_memory=[\(summary.skippedInsufficientMemory.joined(separator: ", "))]")
        }
        if !summary.failed.isEmpty {
            parts.append("failed=[\(summary.failed.joined(separator: ", "))]")
        }
        if !summary.selfTestFailed.isEmpty {
            parts.append("selftest_failed=[\(summary.selfTestFailed.joined(separator: ", "))]")
        }
        if !summary.retired.isEmpty {
            parts.append("retired=[\(summary.retired.joined(separator: ", "))]")
        }
        logger.info(
            "Startup preload complete in \(StartupPreloader.secs(elapsed)): \(parts.joined(separator: " "))")
        // Selected candidates left cold for memory or a slot keep trying
        // (`ProviderLoop+SelectedModelRecovery`); a stalled or stopped run
        // does not.
        if !Task.isCancelled, !isShuttingDown, !startupPreloadStopRequested {
            enqueueSelectedModelRecovery(summary.skippedInsufficientMemory + summary.failedInsufficientMemory
                + summary.notAttempted)
        }
        // Autopilot's kept placements: adopted once verified, else withdrawn.
        await settleAutopilotRelaunch()
        // Also runs when registration already proceeded after the preload timeout.
        // Self-tests and their foreground leases have finished before this point.
        await refreshModelCalibration()
        if !Task.isCancelled, !isShuttingDown, !servingDrain.refusing {
            await updateAggregateCapacity()
        }
        startupPreloadTask = nil
        startupPreloadStopRequested = false
        startupPreloadCandidate = nil
        writeDaemonState()
    }

    /// A stalled driver stops before its next candidate; its current step is
    /// never interrupted (`superviseTransitions`).
    private func startupPreloadCanLoadMore() -> Bool {
        !startupPreloadStopRequested && modelSlots.count < maxModelSlots
    }

    private func markStartupPreloadReached(_ modelID: String) {
        if let index = startupPreloadPendingModels.firstIndex(of: modelID), index > 0 {
            startupPreloadPendingModels.removeFirst(index)
        }
        startupPreloadCandidate = (modelID, .now)
        transitionGenerations.begin(.startupPreload, subject: modelID)
        writeDaemonState()
    }

    // MARK: - Preload steps (production wiring, overridable in tests)

    private func startupPreloadFreeMemoryGb() async -> Double {
        if let override = startupPreloadFreeMemoryOverride {
            return await override()
        }
        return await availableMemoryGb()
    }

    /// Before a model is skipped for its size: weights kept from its own read
    /// count as used here, beside the room asked for the same weights.
    private func reclaimForStartupPreload() async {
        startupReadOnce?.dropKeptWeights(.noRoom)
        await releaseReclaimableMemoryForLoad()
    }

    /// Nobody is served before registration, except by the local endpoint with
    /// a model of this start that is already loaded. A start that loads model
    /// by model opens that endpoint later, and begins every read itself.
    private func startupPreloadWillLoad(_ modelID: String, next: String?) {
        let isModelByModel = startupModelReads != nil
        startupReading.willLoad(
            modelID,
            next: isModelByModel ? nil : next.flatMap { startupEarlyRead(of: $0) },
            nobodyIsServed: startupPreloadGateWaiter != nil && !servingDrain.refusing
                && (modelSlots.isEmpty || loopConfig.localEndpoint == nil
                    || (isModelByModel && localServerTask == nil)))
    }

    private func startupPreloadLoad(modelId: String) async throws {
        defer {
            // The first load took its kept weights or never will: however it
            // ended, they mustn't stand in the way of the next model.
            startupReadOnce?.dropKeptWeights(.loadIsOver)
            startupModelReads?.loadEnds()
        }
        if let modelReads = startupModelReads {
            guard await modelReads.loadBegins(modelId) else { throw CancellationError() }
            try Task.checkCancellation()
        }
        if let override = startupPreloadLoadOverride {
            try await override(modelId)
            return
        }
        // allowEviction: false — the preloader's freeMemoryGb pre-check is a
        // fast skip, but the authoritative no-evict enforcement lives INSIDE
        // ensureModelLoaded's serialized critical section, so an interleaved
        // local-endpoint load can't make it stale. A candidate that would
        // require evicting an earlier preload (or any resident model) fails
        // here and is WARN-logged by the preloader; the lazy-load path (which
        // MAY evict, as always) remains the fallback for live traffic.
        try await ensureModelLoaded(modelId: modelId, allowEviction: false,
            autopilotRelaunch: autopilotRelaunchKept.contains(modelId))
    }

    /// Before registration only a local-endpoint request can preempt the
    /// excluded shape warmup, so the first routed prompt finds its kernels
    /// compiled. The registration gate's timeout still bounds the whole preload.
    private func startupPreloadShapeWarmup(modelId: String) async {
        guard !Task.isCancelled, !isShuttingDown, !servingDrain.refusing,
            let slot = modelSlots[modelId], !modelsUnloading.contains(modelId) else { return }
        await slot.engineV2.runShapeWarmupBeforeServing()
    }

    private func startupPreloadSelfTest(modelId: String) async throws -> Duration {
        if let override = startupSelfTestOverride {
            return try await override(modelId)
        }
        // Bounded: a wedged decode fails the self-test instead of stalling the
        // driver (and the remaining models' warmup) forever.
        let me = self
        return try await withThrowingTaskGroup(of: Duration.self) { group in
            group.addTask { try await me.runStartupSelfTestDecode(modelId: modelId) }
            group.addTask {
                try await taskSleep( Self.startupSelfTestTimeout)
                throw InferenceError.generationFailed(
                    "startup self-test timed out after \(Self.startupSelfTestTimeout.components.seconds)s")
            }
            guard let first = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return first
        }
    }

    /// Fail-closed retirement: unload the model and drop it from the
    /// advertised set for this run, so registration (which filters
    /// `loopConfig.models` through `advertisedModels`) never announces it.
    /// The persisted loaded-model set is updated by `unloadModel`.
    ///
    /// Post-registration retirement (the gate timed out, so the coordinator
    /// client is already live and the initial `register` carried this model):
    /// this automatic retirement path communicates removal by registration
    /// (`models_update` is additive; operator switches use `models_replace`), so mirror the
    /// hard-swap drop (`dropAdvertisedBuild`) — remove it from the client's
    /// advertised store — and force a reconnect so a fresh `register`
    /// announces the shrunken set. Pre-registration (the common case:
    /// preload finished inside the gate) both are nil and the `run()` filter
    /// handles it with no extra traffic.
    private func retireModelAfterFailedSelfTest(modelId: String) async {
        // Tombstone for the whole retirement, including the unload drain:
        // with the slot still resident, a concurrent same-id prefetch sees
        // `.alreadyAvailable` and its verified-insert would re-advertise the
        // failed model, undoing the fail-closed removal below.
        retiringModels.insert(modelId)
        defer { retiringModels.remove(modelId) }
        // Durable fail-closed mark, keyed by the bytes that failed: the
        // tombstone above dies with this function, but a prefetch whose
        // scan/hash suspension spans this whole retirement must STILL
        // refuse to re-advertise the same weights (`applyVerifiedPrefetch`
        // checks this map). A future build with a different hash clears it
        // there and gets its chance.
        // ALWAYS mark, from the SLOT-BOUND hash or the "" sentinel — never
        // the scanner maps: those keep a previous value when recomputation
        // fails, so a stale H1 could be recorded while H2's bytes actually
        // loaded and failed, and a later verified H2 would sail past the
        // record. `cacheEligibleWeightHash` is the slot's own verified
        // binding for the bytes it loaded; absent that (or a cold retire),
        // the sentinel refuses every same-id build until a daemon restart —
        // conservative, fail-closed.
        failedSelfTestHashes[modelId] =
            modelSlots[modelId]?.cacheEligibleWeightHash ?? ""
        // Un-advertise BEFORE unloading so unloadModel's own
        // refresh-then-regrow runs against the SHRUNKEN serving set — with
        // the old order the regrow was sized under the retiring model's
        // floor and survivors stayed under-granted until the next lifecycle
        // event (grant clamps are min(granted, current); heartbeats cannot
        // heal upward).
        advertisedModels.removeValue(forKey: modelId)
        // Remove from the client's advertised store BEFORE the drain (any
        // reconnect that happens during it re-registers without the failed
        // model) — but do NOT force the reconnect yet: cancelling the
        // WebSocket here would cancelAllInflight() and interrupt every
        // unrelated in-flight request rather than letting them ride out the
        // target's drain window. Until the post-drain reconnect lands, a
        // newly routed request for the retired id can still arrive and 404
        // at the advertised guard — bounded, and absorbed by the
        // coordinator's dispatch retry machinery.
        await coordinatorClient?.unadvertiseModel(modelId)
        await unloadModel(modelId)
        // Another task may already own the drain (unloadModel returns
        // immediately for modelsUnloading ids) — hold the tombstone until
        // the slot is actually gone, or a same-id prefetch landing between
        // our defer and the real unload end would re-advertise the failed
        // build against a still-resident slot. A failed unload (`failUnload`)
        // keeps its slot until restart; the durable mark above still refuses
        // its bytes, so the retirement finishes without waiting for it.
        if modelsUnloading.contains(modelId) {
            try? await waitForModelUnload(modelId)
        }
        // Cold retirement (the model never held a slot): unloadModel
        // no-ops, so relax the reserve and regrow survivors here.
        await refreshActivationReserve()
        await resliceGrowSurvivors()
        await updateAggregateCapacity()
        scheduleRetirementReconnect()
    }

    /// The reconnect that communicates a removal (`models_update` is
    /// additive; a fresh register is the wire mechanism) — DETACHED and
    /// COALESCED. Detached: the startup preloader awaits retirement inline,
    /// so waiting here would stall every remaining preload candidate
    /// behind a busy box. Coalesced: a burst of retirements needs one
    /// re-registration, and the client store already excludes every
    /// retired id (un-advertised synchronously above) by the time it
    /// fires. The wait lets unrelated in-flight work ride out first —
    /// closing the socket cancels EVERY in-flight request on the box
    /// (`.disconnected` → cancelAllInflight), not just the retired
    /// model's (already drained by unloadModel) — bounded by the shutdown
    /// drain budget. Until it lands, a routed request for a retired id
    /// 404s at the advertised guard and the coordinator's dispatch retry
    /// absorbs it: the wait extends that bounded window, it does not add
    /// a failure mode.
    /// True while `modelId` must be refused because of a failed self-test:
    /// mid-retirement (tombstone), or retired and un-advertised with the
    /// durable failed-hash record standing while the coordinator's
    /// registered inventory has not yet converged (reconnect pending). Both
    /// are `slot_state` rejections — the coordinator reroutes to a provider
    /// whose build passed.
    internal func isRefusedByRetirement(_ modelId: String) -> Bool {
        retiringModels.contains(modelId)
            || (advertisedModels[modelId] == nil && failedSelfTestHashes[modelId] != nil)
    }

    private func scheduleRetirementReconnect() {
        requestPlannedReconnect()
    }

    // MARK: - Self-test decode (the serving path)

    /// One-token greedy decode through the SAME path a routed request takes:
    /// `MultiModelBatchSchedulerEngine` over the loaded slot's EngineV2 bridge via
    /// `MLXOpenAIService.streamChatCompletionFrames`. Forces end-to-end
    /// warmth — Metal JIT, compiled decode buckets, chat-template render —
    /// with a tiny prompt. Holds a local reservation so eviction can't pull
    /// the model out from under the decode.
    internal func runStartupSelfTestDecode(modelId: String) async throws -> Duration {
        guard let slot = modelSlots[modelId], !modelsUnloading.contains(modelId) else {
            throw InferenceError.noModelLoaded
        }
        localReservations.reserve(modelId)
        defer {
            localReservations.release(modelId)
            modelSlots[modelId]?.lastInferenceAt = .now
        }

        let tokenizer = slot.tokenizer
        let modelType = slot.modelType
        let slotContainer = slot.container
        let slotDiffusionContainer = slot.modelContainer.diffusion
        let slotIsVLM = slot.isVLM
        let slotEngineV2 = slot.engineV2
        let slotVisionGate = slot.visionGate(kvBudget: kvBudget)

        let request = OpenAIChatCompletionRequest(
            model: modelId,
            messages: [OpenAIChatMessage(role: .user, content: .text("Hi"))],
            reasoningParser: Self.inferReasoningParser(for: modelType),
            stream: true,
            temperature: 0,
            maxTokens: 1
        )

        let engine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [modelId: .init(
                    tokenizer: tokenizer, modelType: modelType,
                    container: slotContainer, diffusionContainer: slotDiffusionContainer, isVLM: slotIsVLM,
                    engineV2Bridge: slotEngineV2,
                    visionGate: slotVisionGate)]
            },
            defaultMaxTokens: Self.schedulerDefaultMaxTokens,
            measurementPurpose: .startupWarmup
        )
        let service = MLXOpenAIService(engine: engine)

        let clock = ContinuousClock()
        let start = clock.now
        let frames = try await service.streamChatCompletionFrames(request: request)
        var frameCount = 0
        for try await _ in frames {
            frameCount += 1
        }
        guard frameCount > 0 else {
            throw InferenceError.generationFailed("startup self-test produced no output frames")
        }
        let elapsed = clock.now - start
        // The stream can end before the bridge releases the request's service
        // charge, and calibration (scheduled when the driver finishes) starts
        // only on an idle Mac: without this wait it waited for the next
        // capacity tick.
        _ = await slotEngineV2.awaitRequestsReleased()
        return elapsed
    }
}
