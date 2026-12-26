/// ProviderLoop -- unified local OpenAI-compatible HTTP endpoint.
///
/// Serves a local endpoint alongside coordinator serving, backed by the SAME
/// loaded models (modelSlots) so weights load once and local + coordinator
/// requests share one continuous-batching engine and KV-cache budget.

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
import NIOCore
import ProviderHardwareTelemetry
#if canImport(os)
import os
#endif

// MARK: - Unified local endpoint

/// Serves a local OpenAI-compatible HTTP endpoint alongside coordinator serving,
/// backed by the SAME loaded models (`modelSlots`) so weights load once and
/// local + coordinator requests feed the same continuous-batching engine and the
/// same `GlobalKVCacheBudget` (so reported capacity reflects local load too).
///
/// Kept as a same-file extension so it can reach `ProviderLoop`'s private model
/// registry / load path without loosening their access for the whole module.
extension ProviderLoop {
    /// Start the local endpoint (idempotent). Runs the shared HTTP app in a
    /// child task; its registry closures reach back into this actor. Me first
    /// is on before the endpoint can take a request.
    func startLocalEndpoint(_ cfg: LocalInferenceHTTPConfig) {
        guard localServerTask == nil else { return }
        guard hasRegistrationNumbers else {
            logger.error("Local OpenAI endpoint not started: this start is still checking its model files")
            return
        }
        do {
            try LocalBindPolicy.validateBind(host: cfg.host, authRequired: cfg.requiresAuth)
        } catch {
            logger.error("Local OpenAI endpoint refused to start on \(cfg.host):\(cfg.port): \(error)")
            noteLocalEndpointFailure(Self.localAPIFailure(cfg, error: error))
            return
        }
        enableMeFirstIfConfigured()
        // A pair's API takes requests only while its pair does: none before its slot's admission opens.
        syncClusterPairGate()
        // Fires only once OUR server has actually bound the socket — the
        // authoritative bind signal. We publish discovery here (never from a
        // best-effort HTTP probe that a foreign process on the same port
        // could answer). If the bind fails, runService throws below and this
        // never runs, so no stale/foreign discovery record is written.
        let app = makeLocalEndpointApplication(cfg, onServerRunning: { [weak self] channel in
            // The port actually bound: the configured one, or the one the
            // system chose for port 0.
            let bound = channel.localAddress?.port.flatMap { UInt16(exactly: $0) }
            await self?.onLocalEndpointBound(cfg, port: bound ?? cfg.port)
        })
        let log = logger
        localServerTask = Task { [weak self] in
            do {
                try await app.runService(gracefulShutdownSignals: [])
            } catch is CancellationError {
                // expected on shutdown
            } catch {
                // A bind failure (e.g. port already in use) lands here. We do NOT
                // kill the provider — coordinator serving must stay up — but make
                // the local-endpoint failure loud and operator-actionable, and
                // keep it for `status` and `local`, which would otherwise read
                // the missing API as "Darkbloom network only".
                log.error("Local OpenAI endpoint did NOT bind on \(cfg.host):\(cfg.port) (port already in use?): \(error.localizedDescription). Coordinator serving is unaffected; restart with a free --port to enable the local endpoint.")
                guard !Task.isCancelled else { return }
                await self?.noteLocalEndpointFailure(Self.localAPIFailure(cfg, error: error))
            }
        }
    }

    /// The local API that couldn't listen on `cfg`'s address: another program holds the port (`EADDRINUSE`, or an
    /// error that says so), or what the system answered otherwise, at most 200 characters for `status`'s line.
    static func localAPIFailure(_ cfg: LocalInferenceHTTPConfig, error: Error) -> DaemonState.LocalAPIFailure {
        let code = (error as? IOError)?.errnoCode
        if code == EADDRINUSE || String(describing: error).contains(String(cString: strerror(EADDRINUSE))) {
            return .init(host: cfg.host, port: cfg.port, portInUse: true)
        }
        let reason = code.map { String(cString: strerror($0)) } ?? String(describing: error)
        return .init(host: cfg.host, port: cfg.port, portInUse: false, reason: String(reason.prefix(200)))
    }

    /// Records why the local endpoint isn't up, and publishes it at once.
    private func noteLocalEndpointFailure(_ failure: DaemonState.LocalAPIFailure) {
        awaitsLocalAPI = false
        localEndpointFailure = failure
        writeDaemonState()
    }

    /// Turns me first on where the owner's settings want it
    /// (`ProviderLoopConfig.meFirstIdle`): the endpoint's requests are then
    /// owner use (`acquireModelForLocal`, `releaseLocalReservation`).
    func enableMeFirstIfConfigured() {
        guard let idle = loopConfig.meFirstIdle else { return }
        enableMeFirst(idle: idle)
    }

    /// The local endpoint's application over this loop's models. Its registry
    /// closures reach back into this actor; `onServerRunning` fires once the
    /// socket is bound.
    func makeLocalEndpointApplication(
        _ cfg: LocalInferenceHTTPConfig,
        onServerRunning: @escaping @Sendable (any Channel) async -> Void = { _ in }
    ) -> LocalInferenceApplication {
        // One partition for this local application's Super prefix reuse,
        // separate from every authenticated coordinator scope.
        let superCacheScope = "local-super-" + UUID().uuidString
        let localCachePolicy = RequestCachePolicy.localServing()
        return makeLocalInferenceApplication(
            config: cfg,
            defaultMaxTokens: Self.schedulerDefaultMaxTokens,
            acquire: { [weak self] modelId in
                guard let self else { throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId) }
                return try await self.acquireModelForLocal(modelId)
            },
            tokenizerProvider: { [weak self] modelId in
                guard let self else { throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization }
                return try await self.resolveTokenizerForLocal(modelId)
            },
            availableModels: { [weak self] in
                guard let self else { return [] }
                return await self.advertisedLocalModelIds()
            },
            mtpSlots: { [weak self] in
                guard let self else { return [] }
                return await self.mtpSlotMetricsSamplesForLocal()
            },
            pressureSample: { [weak self] in
                guard let self else { return nil }
                return await self.pressureMetricsSampleForLocal()
            },
            admissionMetrics: { [weak self] in
                guard let self else { return nil }
                return await self.admissionMetricsSampleForLocal()
            },
            hardwareMetrics: HardwareTelemetryObserver.liveMetricsProvider(),
            responseTracker: localResponseTracker,
            onServerRunning: onServerRunning,
            modelTypeProvider: { [weak self] modelId in
                await self?.localModelTypeForAudioAdmission(modelId)
            },
            managedSuperEngine: { [weak self] body, request, logprobs in
                guard request.model == NemotronSuperServingPolicy.modelID else { return nil }
                return NemotronSuperLocalEndpointEngine(body: body, hasMedia: MediaIngest.hasMedia(request),
                    cacheScope: superCacheScope, acquire: { [weak self] in
                        guard let self else { throw MultiModelBatchSchedulerEngineError.modelNotLoaded(request.model) }
                        return try await self.acquireNemotronSuperForLocal(request.model)
                    }, logprobs: logprobs, cachePolicy: localCachePolicy)
            },
            modelLimits: { [weak self] modelId in
                await self?.localModelLimits(modelId)
            },
            localCachePolicy: localCachePolicy
        )
    }

    /// Resident identity wins during a catalog/slot transition; no load occurs.
    func localModelTypeForAudioAdmission(_ modelId: String) -> String? {
        modelSlots[modelId]?.modelType ?? advertisedModels[modelId]?.modelType
    }

    /// What the router's `/v1/models` says of a model this Mac serves: the input it takes, and once it is loaded its
    /// limits as its engine admits them. A single Mac lists its window as the context and the output: a prompt and
    /// its output together may fill it. A pair lists its own limits, the context and the output its mode serves the
    /// owner (`ownerServed`, at least what its slot reports to the coordinator): a `max_tokens` past its output is
    /// cut to it.
    func localModelLimits(_ modelId: String) -> LocalModelLimits? {
        let input = localInputModalities(modelId)
        guard let slot = modelSlots[modelId] else { return input.map { LocalModelLimits(inputModalities: $0) } }
        if let pair = slot.modelContainer.clusterPair {
            return LocalModelLimits(served: pair.ownerServed, inputModalities: input)
        }
        return LocalModelLimits(window: slot.engineV2.advertisedContextTokens ?? slot.sizing.maxContextLength,
                                inputModalities: input)
    }

    /// The input a local request for a model may carry (`LocalInputModalities`): on a pair's leader, what its slot
    /// takes, unknown until the slot is published; on one Mac, what the model it advertises takes.
    func localInputModalities(_ modelId: String) -> [String]? {
        if isClusterMember { return modelSlots[modelId].map { LocalInputModalities.of(pair: $0.engineV2) } }
        return advertisedModels[modelId].map { LocalInputModalities.of($0) }
    }

    /// Invoked by Hummingbird once the local endpoint socket is bound and
    /// listening. Publishes the discovery record so `darkbloom local` /
    /// local-first clients find the unified endpoint — only now that the bind is
    /// CONFIRMED to be ours.
    private func onLocalEndpointBound(_ cfg: LocalInferenceHTTPConfig, port: UInt16) {
        let mode = isClusterMember ? "the pair's leader, beside Darkbloom" : "unified mode"
        logger.info("Local OpenAI endpoint listening on \(cfg.host):\(port) (\(mode))")
        localEndpointFailure = nil
        awaitsLocalAPI = false
        try? LocalEndpoint.writeInfo(LocalEndpoint.Info(
            host: cfg.host,
            port: port,
            apiKey: cfg.authToken ?? "",
            version: ProviderCore.version,
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedAt: ISO8601DateFormatter().string(from: Date())
        ))
    }

    /// Stop the local endpoint server, if running, and remove its discovery record.
    func stopLocalEndpoint() {
        guard localServerTask != nil else { return }
        localServerTask?.cancel()
        localServerTask = nil
        localEndpointFailure = nil
        // Only this process's record: an endpoint that never listened wrote none, and another server's stays.
        LocalEndpoint.removeInfo(ifPID: ProcessInfo.processInfo.processIdentifier)
    }

    /// Acquire a resident model for a LOCAL request: ensure it's loaded, then
    /// hold a local reservation (released by the engine when the stream ends) so
    /// the idle monitor and load-gate eviction can't pull it mid-stream. Loading
    /// goes through the same `ensureModelLoaded` gate as coordinator requests, so
    /// the shared `GlobalKVCacheBudget` and memory admission apply uniformly.
    /// The reservation is the owner's use of this Mac for me first, from the
    /// moment it is taken until `releaseLocalReservation`; a request refused
    /// before it is never counted.
    func acquireModelForLocal(_ modelId: String, managedSuper: Bool = false) async throws
        -> MultiModelBatchSchedulerEngine.AcquiredModel {
        // The generic engine never serves Super: its owner renders and parses.
        guard managedSuper || !isNemotronSuperIdentity(modelId) else {
            throw MultiModelBatchSchedulerEngineError.requestRejected(
                "\(modelId) is served only through chat completions")
        }
        // A pair's leader loads nothing: it serves its pair slot's lanes.
        if isClusterMember { return try await acquireClusterPairForLocal(modelId) }
        // Fast-path drain/shutdown reject; an authoritative re-check follows the
        // `await` below, right before the reservation is taken (see comment there).
        try throwIfRefusingNewLocalWork(modelId: modelId)
        do {
            try await ensureModelLoaded(modelId: modelId)
        } catch is ModelRuntimeIneligibleError {
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        } catch let err as InferenceError {
            // Map load failures to the engine's typed errors (404 / 503). A shipping-profile refusal
            // (`ShippingProfileLoadRefusal`) passes through: the local API answers it 503 with its code.
            switch err {
            case .invalidModelDirectory, .noModelLoaded:
                throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
            default:
                throw MultiModelBatchSchedulerEngineError.queueFull("local capacity unavailable for \(modelId)")
            }
        }
        await waitForMTPUpgrade(modelId)
        guard let slot = modelSlots[modelId] else {
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        }
        // Authoritative re-check: `ensureModelLoaded` above is a suspension
        // point, so draining or shutdown may have begun while we were parked.
        // No `await` sits between this check and `reserve`, so on the actor it
        // is atomic — the reservation is either refused or counted in
        // `hasInflightWork` before any drain snapshot can miss it.
        try throwIfRefusingNewLocalWork(modelId: modelId)
        let nativeLease = try nativeMiMoConsumerLease(modelID: modelId, entry: .init(
            tokenizer: slot.tokenizer, modelType: slot.modelType, container: slot.container,
            diffusionContainer: slot.modelContainer.diffusion, isVLM: slot.isVLM,
            engineV2Bridge: slot.engineV2, visionGate: slot.visionGate(kvBudget: kvBudget)))
        // The owner's use starts with the reservation, past every refusal.
        // Nothing below throws or suspends, so the request always gets the
        // release token that ends its use (`releaseLocalReservation`).
        localReservations.reserve(modelId)
        noteLocalUse(.start)
        modelSlots[modelId]?.lastInferenceAt = .now
        let release: @Sendable (String) async -> Void = { [weak self] mid in
            await self?.releaseLocalReservation(mid)
        }
        // Me first: while this request waits in the engine's queue, Darkbloom
        // work on the model that is still queued gives way. In shared mode
        // there is no closure, so the request isn't watched at all.
        var makeRoomForOwner: (@Sendable () async -> Void)?
        if meFirst != nil {
            makeRoomForOwner = { [weak self] in await self?.giveWayToOwner(modelId: modelId) }
        }
        return MultiModelBatchSchedulerEngine.AcquiredModel(
            tokenizer: slot.tokenizer,
            releaseToken: OneShotRelease(release: release, modelId: modelId, nativeConsumerLease: nativeLease),
            // From the loaded slot, not advertisedModels — correct during the
            // hard-swap drop window (see ModelSlot.modelType).
            modelType: slot.modelType,
            container: slot.container,
            diffusionContainer: slot.modelContainer.diffusion,
            isVLM: slot.isVLM,
            // ONE ENGINE (v0.7.5): local requests route through the same v2
            // bridge as coordinator requests; the vision gate covers the
            // legacy VLM media path's memory reservations.
            engineV2Bridge: slot.engineV2,
            visionGate: slot.visionGate(kvBudget: kvBudget),
            makeRoomForOwner: makeRoomForOwner
        )
    }

    /// A local Super request: the ordinary local acquisition (load gates and
    /// reservation), resolved to the slot's own owner.
    func acquireNemotronSuperForLocal(_ modelId: String) async throws -> NemotronSuperLocalEndpointEngine.Lease {
        let acquired = try await acquireModelForLocal(modelId, managedSuper: true)
        guard let owner = modelSlots[modelId]?.modelContainer.nemotronSuper,
            owner.bridge === acquired.engineV2Bridge else {
            await acquired.releaseToken.fire()
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        }
        let release = acquired.releaseToken
        return .init(owner: owner, release: { await release.fire() }, makeRoomForOwner: acquired.makeRoomForOwner)
    }

    /// Drop one local in-flight reservation for a model, which ends that
    /// request's use for me first. The request's `OneShotRelease` calls this
    /// once, however the request ends: it completes, the engine fails it, it
    /// is cancelled or its client disconnects. A release with no reservation
    /// to drop ends no use.
    func releaseLocalReservation(_ modelId: String) {
        if localReservations.isReserved(modelId) {
            localReservations.release(modelId)
            noteLocalUse(.end)
        }
        modelSlots[modelId]?.lastInferenceAt = .now
    }

    /// Whether a model currently has a local request in flight. Used by the idle
    /// monitor and eviction so they never unload a model a local stream is using.
    func hasLocalReservation(_ modelId: String) -> Bool {
        localReservations.isReserved(modelId)
    }

    /// Resolve tokenizer metadata for local token-utility endpoints. Read-only,
    /// so (unlike `acquireModelForLocal`) it takes no reservation.
    func resolveTokenizerForLocal(
        _ modelId: String?
    ) async throws -> MultiModelBatchSchedulerEngine.TokenizerResolution {
        if let modelId {
            guard let slot = modelSlots[modelId] else {
                throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
            }
            return .init(tokenizer: slot.tokenizer, modelType: slot.modelType)
        }
        if let firstKey = modelSlots.keys.sorted().first, let slot = modelSlots[firstKey] {
            return .init(tokenizer: slot.tokenizer, modelType: slot.modelType)
        }
        throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
    }

    /// The advertised `/v1/models` catalog for the local endpoint — everything
    /// this provider is configured to serve, not just the resident subset.
    func advertisedLocalModelIds() -> [String] {
        advertisedModels.keys.sorted()
    }

    /// Per-resident-slot MTP posture for the unified local endpoint's
    /// `/metrics` — the same bridge snapshot the capacity tick feeds into
    /// `DaemonSlotPostureBuilder`, keyed by model id.
    func mtpSlotMetricsSamplesForLocal() async -> [MTPSlotMetricsSample] {
        var samples: [MTPSlotMetricsSample] = []
        samples.reserveCapacity(modelSlots.count)
        let bridges = modelSlots.map { (model: $0.key, bridge: $0.value.engineV2) }
            .sorted { $0.model < $1.model }
        for entry in bridges {
            guard let sample = await entry.bridge.localMetricsSample(model: entry.model),
                modelSlots[entry.model]?.engineV2 === entry.bridge else { continue }
            samples.append(sample)
        }
        return samples
    }
}
