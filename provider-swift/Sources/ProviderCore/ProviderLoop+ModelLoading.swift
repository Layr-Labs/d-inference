/// ProviderLoop -- model load/unload + memory admission.
///
/// `ensureModelLoaded` (weight-hash refresh, KV-budget + free-memory admission,
/// eviction, container/tokenizer/scheduler construction), unload, and the
/// memory-accounting helpers shared by the admission path.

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
    // MARK: - Model Loading

    /// One immutable observation of the model artifacts on disk. Capture and
    /// publication are deliberately separate: reusable SSD loads take two fresh
    /// cryptographic observations around container loading, then publish only
    /// after both hashes match.
    struct WeightHashSnapshot: Sendable {
        let fingerprint: String?
        let hash: String?
        let recomputed: Bool
    }

    /// Capture a hash observation without mutating provider-visible state. The
    /// expensive SHA-256 read runs off-actor so heartbeats and challenges remain
    /// responsive. Non-SSD loads may reuse an unchanged fingerprint/hash pair;
    /// reusable SSD loads always request a fresh cryptographic read.
    func captureWeightHash(
        modelId: String,
        modelPath: URL,
        requireFreshCryptographicHash: Bool = false
    ) async throws -> WeightHashSnapshot {
        if requireFreshCryptographicHash {
            return try await captureFreshCryptographicWeightHash(
                modelId: modelId,
                modelPath: modelPath)
        }
        let priorFingerprint = modelHashFingerprints[modelId]
        let priorHash = SSDPrefixCacheFactory.verifiedWeightHash(liveModelHashes[modelId])
        let hasher = loadWeightHasher
        let refresh = await Task.detached(priority: .utility) {
            () -> WeightHashSnapshot in
            let fingerprint = WeightHasher.snapshotFingerprint(snapshotDir: modelPath)
            if let fingerprint, fingerprint == priorFingerprint, priorHash != nil
            {
                return WeightHashSnapshot(
                    fingerprint: fingerprint,
                    hash: priorHash,
                    recomputed: false)
            }
            return WeightHashSnapshot(
                fingerprint: fingerprint,
                hash: SSDPrefixCacheFactory.verifiedWeightHash(hasher(modelPath, modelId)),
                recomputed: true)
        }.value
        try Task.checkCancellation()
        if isShuttingDown { throw CancellationError() }
        return refresh
    }

    /// Read the full cryptographic hash without a redundant metadata-fingerprint
    /// walk. Callers that already observed a post-load fingerprint can attach it
    /// so publication keeps the cheap non-SSD reload cache coherent.
    private func captureFreshCryptographicWeightHash(
        modelId: String,
        modelPath: URL,
        fingerprint: String? = nil
    ) async throws -> WeightHashSnapshot {
        let hasher = loadWeightHasher
        let hash = await Task.detached(priority: .utility) {
            SSDPrefixCacheFactory.verifiedWeightHash(hasher(modelPath, modelId))
        }.value
        try Task.checkCancellation()
        if isShuttingDown { throw CancellationError() }
        return WeightHashSnapshot(
            fingerprint: fingerprint,
            hash: hash,
            recomputed: true)
    }

    /// Publish a trustworthy observation to attestation/registration state.
    /// Failed observations never replace the last known hash or fingerprint.
    func publishWeightHash(modelId: String, snapshot: WeightHashSnapshot) async {
        guard let hash = snapshot.hash else {
            if snapshot.recomputed {
                logger.warning("Weight hash recompute failed for \(modelId) — keeping previous value")
            }
            return
        }
        if let fingerprint = snapshot.fingerprint {
            modelHashFingerprints[modelId] = fingerprint
        }
        if liveModelHashes[modelId] != hash {
            let previous = liveModelHashes[modelId]?.prefix(16) ?? "unset"
            logger.info("Weight hash refreshed for \(modelId): \(hash.prefix(16))... (was \(previous))")
            liveModelHashes[modelId] = hash
            // Push into the client so a later reconnect re-registers with
            // current models[].weight_hash (the coordinator's per-model
            // catalog filter uses the register-time value).
            if let client = coordinatorClient {
                await client.updateModelWeightHashes(liveModelHashes)
            }
        }
    }

    /// Remove an unverifiable hash from every live attestation/registration
    /// view. Cold serving remains available, but neither cache identity nor a
    /// future reconnect may reuse the daemon-start hash.
    func markWeightHashUnavailable(modelId: String) async {
        let previous = liveModelHashes.removeValue(forKey: modelId)
        modelHashes.removeValue(forKey: modelId)
        modelHashFingerprints.removeValue(forKey: modelId)
        if var model = advertisedModels[modelId] {
            model.weightHash = nil
            advertisedModels[modelId] = model
            if autopilotInventoryModels[modelId] != nil { autopilotInventoryModels[modelId] = model }
        }
        if let previous {
            logger.warning(
                "Weight hash unavailable for \(modelId) — removed stale value \(previous.prefix(16))... and disabled reusable SSD cache")
        } else {
            logger.warning(
                "Weight hash unavailable for \(modelId) — reusable SSD cache disabled")
        }
        if let client = coordinatorClient {
            await client.updateModelWeightHashes(liveModelHashes)
        }
    }

    enum ReusableSSDWeightHashDecision: Equatable {
        case eligible(String)
        case unavailable
        case changed
    }

    static func reusableSSDWeightHashDecision(
        preLoadHash: String?, postLoadHash: String?
    ) -> ReusableSSDWeightHashDecision {
        guard let preLoadHash = SSDPrefixCacheFactory.verifiedWeightHash(preLoadHash),
            let postLoadHash = SSDPrefixCacheFactory.verifiedWeightHash(postLoadHash)
        else { return .unavailable }
        return preLoadHash == postLoadHash
            ? .eligible(preLoadHash)
            : .changed
    }

    /// Complete a reusable SSD load as one fail-closed lifecycle transition.
    /// A missing observation disables SSD reuse for this load while preserving
    /// ordinary cold serving. Two available but different hashes prove artifact
    /// mutation during the load and abort before engine/slot installation.
    func finalizeReusableSSDLoad(
        modelId: String,
        preLoad: WeightHashSnapshot,
        postLoad: WeightHashSnapshot,
        newcomer: EngineV2NewcomerBox
    ) async throws -> String? {
        switch Self.reusableSSDWeightHashDecision(
            preLoadHash: preLoad.hash,
            postLoadHash: postLoad.hash
        ) {
        case .eligible(let cacheHash):
            await publishWeightHash(modelId: modelId, snapshot: postLoad)
            return cacheHash
        case .unavailable:
            await markWeightHashUnavailable(modelId: modelId)
            return nil
        case .changed:
            await newcomer.releaseAfterExternalResources()
            clearCacheAfterConfirmedNativeOwnership()
            // The files are no longer the build whose hash this Mac reports:
            // no registration or attestation may keep the earlier hash. A slot
            // a concurrent load installed meanwhile keeps it: its weights in
            // memory are the verified ones.
            if modelSlots[modelId] == nil { await markWeightHashUnavailable(modelId: modelId) }
            let message =
                "Model '\(modelId)' changed while loading reusable SSD cache state — unloaded"
            recordModelLoadError(model: modelId, message: message)
            throw InferenceError.modelLoadFailed(message)
        }
    }

    /// Load `modelId` if it is not already resident.
    ///
    /// `allowEviction` (default true) gates BOTH eviction points — the
    /// slot-cap LRU eviction and `evictUntilAvailable`'s memory reclamation.
    /// The startup preload passes `false`: a later preload candidate must
    /// never churn out an earlier one (it is skipped with a WARN and left to
    /// the lazy-load path instead). Live traffic keeps the default. The
    /// checks run INSIDE the `isLoadingAny` critical section, so an
    /// interleaved local-endpoint load cannot make the no-evict verdict
    /// stale.
    ///
    /// When MTP is configured, the shared spec-dec funnel resolves and sizes
    /// the assistant before admission. The target remains independently
    /// loadable: assistant headroom failure selects target-only decode.
    internal func ensureModelLoaded(
        modelId: String, allowEviction: Bool = true, revisionUpdate: Bool = false,
        revisionDirectory: URL? = nil, autopilotCommandId: String? = nil, autopilotRelaunch: Bool = false
    ) async throws {
        if isClusterMember {
            // A member loads nothing: only its live pair slot is resident, and
            // anything else keeps the member guard's own refusal.
            guard clusterPairSlotServes(modelId) else { throw ClusterMemberControlError.incompatibleConfiguration }
            return
        }
        try GLM5NextLoadFaultState.requireHealthy(modelType: advertisedModels[modelId]?.modelType)
        try requireNativeMiMoProcessWorkAllowed()
        try refuseClosingNativeMiMoOwner(modelId)
        if !revisionUpdate { await waitForMTPUpgrade(modelId) }
        try checkAutopilotLoadOwnership(autopilotCommandId)
        guard autopilotServesModel(modelId)
            || (autopilotCommandId != nil && autopilotCommand?.commandId == autopilotCommandId
                && autopilotCommand?.loadModelId == modelId)
            // The startup preload's load of a placement this start keeps.
            || (autopilotRelaunch && autopilotRelaunchKept.contains(modelId))
        else { throw InferenceError.modelLoadFailed("model_not_selected") }
        try checkAutopilotLoadOwnership(autopilotCommandId)
        try ModelRuntimeRequirements.requireEligible(
            modelID: modelId, available: loopConfig.runtimeCapabilities)
        if isShuttingDown {
            throw CancellationError()
        }

        try throwIfRetiring(modelId)
        try checkAutopilotLoadOwnership(autopilotCommandId)

        while modelsUnloading.contains(modelId) {
            try await waitForModelUnload(modelId)
            if isShuttingDown { throw CancellationError() }
        }
        // Retirement can begin during any of the suspensions above/below —
        // the entry guard alone does not cover a request that was already
        // parked when the tombstone landed. Re-check before every
        // resident-slot return.
        try throwIfRetiring(modelId)
        try checkAutopilotLoadOwnership(autopilotCommandId)

        if modelSlots[modelId] != nil {
            return
        }

        if modelsLoading.contains(modelId) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                loadingWaiters[modelId, default: []].append(cont)
            }
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }
            while modelsUnloading.contains(modelId) {
                try await waitForModelUnload(modelId)
                if isShuttingDown { throw CancellationError() }
            }
            // Same rule after the loading-waiter resume: the load we waited
            // on may have FAILED its self-test and begun retiring while we
            // were parked.
            try throwIfRetiring(modelId)
            try checkAutopilotLoadOwnership(autopilotCommandId)
            if modelSlots[modelId] != nil { return }
            try await ensureModelLoaded(
                modelId: modelId, allowEviction: allowEviction, revisionUpdate: revisionUpdate,
                revisionDirectory: revisionDirectory, autopilotCommandId: autopilotCommandId)
            return
        }

        guard let modelPath = revisionDirectory ?? ModelScanner.resolveLocalPath(modelID: modelId) else {
            throw InferenceError.invalidModelDirectory(
                "Model '\(modelId)' not found in local HuggingFace cache"
            )
        }

        guard let modelInfo = advertisedModels[modelId] else {
            throw InferenceError.invalidModelDirectory(
                "Model '\(modelId)' not in advertised model list"
            )
        }
        // Outside production's build, no model loads beside production serving on this Mac (`ClusterGPUHold`): refused
        // here, before any eviction, weight hash or load reservation, as a transient 503. A loaded model keeps serving.
        if let reason = (productionServesForTesting ?? { ClusterGPUHold.productionServesHere() })() {
            recordModelLoadError(model: modelId, message: reason)
            throw InferenceError.modelLoadFailed(reason)
        }
        // GLM loads only the exact catalog build on qualifying hardware, bound
        // to GLM5NextCoordinatorServing.maximumContextLength, through its
        // managed native load. Refuse everything else before any reservation.
        let glmServing: GLM5NextServingPlan?
        let glmPreparation: SpecDecPreparation?
        if GLM5NextPromptPolicy.applies(modelType: modelInfo.modelType) {
            do {
                let serving = try await coordinatorGLM5NextPlan(
                    modelId: modelId, modelInfo: modelInfo, directory: modelPath,
                    restoringVerifiedSnapshot: revisionUpdate && revisionDirectory == nil
                        && modelRevisionActivationID == modelId)
                let preparation = try GLM5NextLoadFunnel.preparation(plan: serving.plan,
                    mode: loopConfig.config.backend.mtpMode,
                    externalPath: loopConfig.config.backend.mtpDrafterPath)
                try GLM5NextLoadFunnel.requireNativeMTP(preparation)
                (glmServing, glmPreparation) = (serving, preparation)
            } catch let ineligible as ModelRuntimeIneligibleError {
                // Keep the permanent-ineligibility marker intact for routing.
                recordModelLoadError(model: modelId, message: ineligible.localizedDescription)
                throw ineligible
            } catch let glmError as GLM5NextManagedLoadError {
                // The preflight found a file of the verified build missing, of
                // another size or changed since the plan was taken: no
                // registration or attestation may keep the earlier hash. A slot
                // a concurrent load installed meanwhile keeps it: its weights in
                // memory are the verified ones. The other refusals say nothing
                // about the files.
                switch glmError {
                case .changed:
                    if modelSlots[modelId] == nil { await markWeightHashUnavailable(modelId: modelId) }
                case .invalidManifest, .metadata, .admission, .lifecycle, .managedLoadRequired,
                    .identityMismatch, .retirementUnproven, .nativeMTPRequired:
                    break
                }
                let message = "Model '\(modelId)' (glm5_next) cannot load: "
                    + GLM5NextCoordinatorServing.describe(glmError)
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            } catch {
                let message = "Model '\(modelId)' (glm5_next) cannot load: "
                    + GLM5NextCoordinatorServing.describe(error)
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            }
        } else { (glmServing, glmPreparation) = (nil, nil) }
        let glmPlan = glmServing?.plan
        // Super builds its own owner and speculates with its embedded head;
        // neither the generic loaders nor the assistant funnel apply.
        let managedSuper = NemotronSuperServingPolicy.isServingIdentity(
            modelID: modelId, modelType: modelInfo.modelType)
        let nativeLoad: MiMoV26ServingLoad?
        if modelInfo.modelType == "mimo_v2" {
            guard let inspected = try MiMoV26OrdinaryServingPolicy.inspect(directory: modelPath, budget: kvBudget) else {
                throw MiMoV26ServingLoadError.nativeOwnerMismatch
            }
            nativeLoad = inspected
        } else { nativeLoad = nil }
        var mtpPreparation: SpecDecPreparation
        if let glmPreparation {
            mtpPreparation = glmPreparation
        } else if managedSuper {
            mtpPreparation = SpecDecPreparation(artifact: nil, status: .disabled(.configDisabled, configured: false))
        } else if let nativeLoad {
            mtpPreparation = try MiMoV26ServingLoad.preparation(mode: loopConfig.config.backend.mtpMode,
                externalPath: loopConfig.config.backend.mtpDrafterPath,
                embeddedArtifactDeclared: nativeLoad.hasEmbeddedMTP)
        } else {
            mtpPreparation = await specDecPreparation(
                modelId: modelId, modelInfo: modelInfo, modelDirectory: modelPath,
                allowDownload: autopilotCommandId == nil)
        }

        // Re-check residency and in-flight loads after the preparation await:
        // a concurrent request for the same cold model can pass the checks
        // above, complete its ENTIRE load (returning `isLoadingAny` to false),
        // and install the slot while this task was suspended. Without this
        // recheck the continuation would start a second load of a resident
        // model — double pending-load reservation, possible eviction of the
        // warm slot, and a leaked bridge.
        while modelsUnloading.contains(modelId) {
            try await waitForModelUnload(modelId)
            if isShuttingDown { throw CancellationError() }
        }
        // specDecPreparation suspended above — a self-test failure can have
        // begun retiring this model meanwhile; the resident return below
        // must not hand the request to the failed build.
        try throwIfRetiring(modelId)
        try checkAutopilotLoadOwnership(autopilotCommandId)
        if modelSlots[modelId] != nil { return }
        if modelsLoading.contains(modelId) {
            try await ensureModelLoaded(
                modelId: modelId, allowEviction: allowEviction, revisionUpdate: revisionUpdate,
                revisionDirectory: revisionDirectory, autopilotCommandId: autopilotCommandId)
            return
        }

        // Serialize loads so concurrent eviction decisions don't interleave
        while isLoadingAny || (!revisionUpdate && modelRevisionActivationID != nil) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                loadGateWaiters.append(cont)
            }
            // Honor cancellation (e.g. shutdown cancelled this preload task
            // while it was suspended at the gate).
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }
            try GLM5NextLoadFaultState.requireHealthy(modelType: modelInfo.modelType)
            while modelsUnloading.contains(modelId) {
                try await waitForModelUnload(modelId)
                if isShuttingDown { throw CancellationError() }
            }
            // Same rule at the load-gate wait's resident return.
            try throwIfRetiring(modelId)
            try checkAutopilotLoadOwnership(autopilotCommandId)
            if modelSlots[modelId] != nil { return }
        }
        try checkAutopilotLoadOwnership(autopilotCommandId)
        // Preparation/load-gate waits may have spanned a complete revision
        // activation. Re-resolve both bytes and metadata before owning the load
        // gate, otherwise a cold preload can resurrect the previous revision.
        if (revisionDirectory == nil && ModelScanner.resolveLocalPath(modelID: modelId) != modelPath) || advertisedModels[modelId] != modelInfo {
            try await ensureModelLoaded(
                modelId: modelId, allowEviction: allowEviction, revisionUpdate: revisionUpdate,
                revisionDirectory: revisionDirectory, autopilotCommandId: autopilotCommandId)
            return
        }
        try GLM5NextLoadFaultState.requireHealthy(modelType: modelInfo.modelType)
        // A revision swap (`revisionUpdate`) holds this model's writer lease.
        // Otherwise a download or verification holding it is transient: refuse
        // retriably so routing moves on instead of failing the provider.
        let glmOwnership: GLM5NextArtifactOwnership?
        do {
            glmOwnership = try glmPlan.map {
                revisionUpdate
                    ? try GLM5NextArtifactOwnership.borrowingCallerLease(
                        plan: $0, heldForModelID: modelRevisionActivationID)
                    : try GLM5NextArtifactOwnership.acquire(plan: $0)
            }
        } catch ModelCatalogError.downloadFailed {
            let message = "Model '\(modelId)' is being downloaded or verified; retry after it finishes"
            recordModelLoadError(model: modelId, message: message)
            throw InferenceError.modelLoadFailed(message)
        }
        defer { glmOwnership?.release() }
        // Super's own slot state refuses its load before either eviction below.
        if managedSuper { try refuseNemotronSuperReload(modelId) }
        // No suspension separates this fence from taking the load gate.
        if let refusal = addonHoldLoadRefusal(for: modelId) { throw refusal }
        isLoadingAny = true
        await syncIdleResidencyHeartbeatSuppression()
        transitionGenerations.begin(.modelLoading)
        let deviceActivity = kvBudget.serviceBudget.beginUnboundedActivity()
        var retainGLMActivity = false
        defer { if !retainGLMActivity { deviceActivity.finish() } }
        // GLM owners an unproven retirement must retain, and the unpublished
        // weight bytes charged to them (the claimed load quotation).
        var glmNewcomer: EngineV2NewcomerBox?
        var glmBundle: ProviderEngineBundle?
        var glmWeightBytes: UInt64 = 0

        // Re-check slot cap after gate (another load may have consumed a slot)
        if modelSlots.count >= maxModelSlots {
            let evictable = evictableModelSlots()
            if evictable.isEmpty || !allowEviction {
                isLoadingAny = false
                releaseLoadGateWaiters()
                await syncIdleResidencyHeartbeatSuppression()
                // Both messages contain "slot" so loadErrorStatusCode maps
                // them to 503 (transient capacity, coordinator reroutes).
                throw InferenceError.invalidModelDirectory(
                    allowEviction
                        ? "All \(maxModelSlots) model slot(s) are active; cannot load '\(modelId)'"
                            + unevictableResidentsSentence()
                        : "All \(maxModelSlots) model slot(s) are occupied and eviction is disabled for this load; cannot load '\(modelId)'"
                )
            }
            if let lru = evictable.min(by: { $0.value.lastInferenceAt < $1.value.lastInferenceAt }) {
                guard await unloadModel(lru.key, forEviction: true) else {
                    isLoadingAny = false
                    releaseLoadGateWaiters()
                    await syncIdleResidencyHeartbeatSuppression()
                    throw InferenceError.invalidModelDirectory(
                        "Selected model slot became unavailable for eviction; retry loading '\(modelId)'")
                }
                noteResidencyUnload(lru.key, cause: .slotLimit)
            }
        }

        // The generation handle survives every load phase and catch cleanup.
        let pendingLoadID = "pending-load:\(modelId)"
        var pendingLoad: PendingModelLoadLease?
        transitionGenerations.begin(.modelLoading, subject: modelId)
        modelsLoading.insert(modelId)
        // The insert happens AFTER the specDecPreparation suspension above —
        // a hard swap during that await can have dropped this model from
        // advertisedModels and pushed a RELAXED reserve while it was in
        // neither basis set. The direct load/probe math below resolves the
        // floor live (and now sees this id via modelsLoading), but the KV
        // budget actor holds the pushed value — re-push so runtime admission
        // carves the floor this load re-pins. Epoch-stamped: a stale
        // concurrent relax cannot land over it.
        await refreshActivationReserve()
        do {
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }

            guard nativeMiMoAllowsReclamation() else {
                throw InferenceError.modelLoadFailed("Native MiMo slot retirement prevents a new load")
            }

            // Load gate: require room for the WEIGHTS plus headroom for ONE
            // request, not a full-concurrency multiple. Concurrency beyond one
            // request is sized dynamically at runtime by the live token budget +
            // GlobalKVCacheBudget (which strictly rejects any request whose KV
            // won't fit real free memory, so this looser gate cannot OOM — worst
            // case a box serves one request at a time). The old gate demanded
            // free ≥ weights × 2.86 (a `× 2.0` here on top of a `× 0.7` discount
            // in availableMemoryGb) and left every small/mid machine unable to
            // load a model it could actually serve. `availableMemoryGb` now
            // clamps to real OS-available memory and subtracts in-flight KV
            // reservations, so dropping the multiplier here is still OOM-safe.
            // The scanner includes the load transient, not just steady weights:
            // eligible native Qwen4 uses its validated incremental-copy envelope;
            // other layouts retain disk×1.2. Activation/minimum KV are additional.
            let targetWeightsGb = Self.loadGateWeightsGb(
                estimatedWeightsGb: nativeLoad?.estimatedWeightsGb
                    ?? GLM5NextLoadFunnel.estimatedWeightsGb(scanned: modelInfo.estimatedMemoryGb, plan: glmPlan),
                extraWeightBytes: 0)
            do {
                // Super's LOAD claim keeps its own system reserve; its gate
                // evaluates that claim's ledger room instead.
                if managedSuper {
                    try await evictUntilNemotronSuperFits(modelInfo, allowEviction: allowEviction)
                } else {
                    try await evictUntilAvailable(
                        weightsGb: targetWeightsGb, allowEviction: allowEviction,
                        waitForQwen4Retirement: Qwen4SupportPolicy.isQwen4ModelType(modelInfo.modelType),
                        targetModelId: modelId)
                }
            } catch let InferenceError.modelLoadFailed(message) {
                // Record for diagnostics so `doctor` shows the operator the exact
                // "Insufficient memory …" reason, then rethrow unchanged.
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            }
            // The assistant is optional and must never make an otherwise
            // loadable target fail. It is charged before allocation when it
            // fits; otherwise this load continues target-only.
            // Weight basis, not a requirement: the helper resolves the
            // headroom AFTER its own memory sample (the floor may move
            // across that suspension, as across the eviction waits above).
            mtpPreparation = await admitSpecDecIfMemoryAllows(
                mtpPreparation, targetWeightsGb: targetWeightsGb)
            var extraWeightBytes = mtpPreparation.artifact?.additionalWeightBytes ?? 0
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }

            // The accepted lease is the allocation permit. Advisory eviction and
            // assistant checks above cannot reserve process memory across awaits.
            if managedSuper {
                try await loadNemotronSuperSlot(modelID: modelId, directory: modelPath,
                                                modelInfo: modelInfo, deviceActivity: deviceActivity)
                return
            }
            if let nativeLoad {
                try await loadNativeMiMoSlot(modelID: modelId, directory: modelPath,
                                             load: nativeLoad, preparation: mtpPreparation)
                try await finishNativeMiMoSlotPublication(modelID: modelId, deviceActivity: deviceActivity)
                return
            }
            do {
                var pendingLoadBytes = GLM5NextLoadFunnel.pendingBytes(
                    scanned: modelInfo.estimatedMemoryGb, plan: glmPlan, extra: extraWeightBytes)
                pendingLoad = await kvBudget.claimPendingLoad(
                    requestID: pendingLoadID, weightBytes: pendingLoadBytes)
                if pendingLoad == nil, extraWeightBytes > 0 {
                    // A concurrent engine may consume only the assistant's margin.
                    // Retry the independently serveable target once, without eviction.
                    mtpPreparation = mtpPreparation.fallingBack(.assistantMemoryUnavailable)
                    extraWeightBytes = 0
                    pendingLoadBytes = GLM5NextLoadFunnel.pendingBytes(
                        scanned: modelInfo.estimatedMemoryGb, plan: glmPlan, extra: 0)
                    pendingLoad = await kvBudget.claimPendingLoad(
                        requestID: pendingLoadID, weightBytes: pendingLoadBytes)
                }
                guard let acceptedLoad = pendingLoad else {
                    throw InferenceError.modelLoadFailed(
                        "Insufficient memory for '\(modelId)' at final load admission")
                }
                pendingLoadLeases[modelId] = acceptedLoad
                if glmPlan != nil { glmWeightBytes = pendingLoadBytes }
            }

            logger.info("Loading model: \(modelId) from \(modelPath.path)")
            // Cold-start load timing (slot-level `model_load_time_ms`): from
            // here to slot install — covering the weight load, sizing, and
            // engine build the coordinator's cold-load routing pays for.
            let loadStartedAt = ContinuousClock.now

            // Re-hash the weights about to be loaded. Refreshing BEFORE the slot
            // goes active guarantees a challenge arriving mid-serve reports the
            // hash of the bytes actually loaded — not the disk state at daemon
            // start. (See `captureWeightHash` for the full rationale.) The
            // managed GLM load instead SHA-256-verifies every manifest file
            // itself before serving; its verified digest replaces both
            // bracketing passes (`verifiedGLM5NextWeightHash`).
            let reusableSSDRequested = PrefixCachePolicy.isEnabled(modelId: modelId)
            let artifactIdentityRequired = glmPlan != nil || reusableSSDRequested
                || ServingPerformanceProfiles.requiresArtifactHash(modelID: modelId)
                || DeadlinePerformanceProfiles.requiresArtifactHash(modelID: modelId)
            var preLoadHash: WeightHashSnapshot?
            var glmIdentitiesBeforeLoad: [VerifiedWeightHashStore.FileIdentity]?
            if let glmPlan {
                glmIdentitiesBeforeLoad = VerifiedWeightHashStore.fileIdentities(snapshotDir: modelPath)
                try glmPlan.weights.recheck()
            } else {
                let observed = try await captureWeightHash(
                    modelId: modelId,
                    modelPath: modelPath,
                    requireFreshCryptographicHash: artifactIdentityRequired)
                if !artifactIdentityRequired {
                    await publishWeightHash(modelId: modelId, snapshot: observed)
                }
                preLoadHash = observed
            }

            if let beforeModelLoad {
                await beforeModelLoad(modelId)
                try Task.checkCancellation()
                if isShuttingDown { throw CancellationError() }
            }
            // A hold that began while hashing ends the load before its weights.
            if let refusal = addonHoldLoadRefusal(for: modelId) { throw refusal }
            // Hashing and hooks may suspend; recheck this exact held owner with
            // current policy and coherent usage before shard allocation begins.
            if let acceptedLoad = pendingLoad, !(await kvBudget.recheckPendingLoad(acceptedLoad)) {
                throw InferenceError.modelLoadFailed(
                    "Insufficient memory for '\(modelId)' at allocation: load headroom changed")
            }
            guard Qwen4ExpLoadFootprint.isCurrent(modelInfo, directory: modelPath) else {
                throw InferenceError.modelLoadFailed(
                    "Native Qwen4 loading footprint changed after admission; rescan the model")
            }
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }
            // Ownership box (Codex-review unwind ordering): every later
            // access to the loading container goes through this box so
            // failure paths can drop the LAST strong reference to the
            // weights BEFORE survivor grants are restored/regrown. Never
            // bind `borrow()` to a long-lived local — that would keep the
            // weights alive past `release()`.
            try checkAutopilotLoadOwnership(autopilotCommandId)
            let newcomer: EngineV2NewcomerBox
            var glmLoad: GLM5NextManagedLoad?
            if let glmPlan, let pendingLoad {
                let load = try await GLM5NextManagedLoad.adopting(plan: glmPlan, budget: kvBudget,
                    permit: pendingLoad, artifactOwnership: glmOwnership)
                glmLoad = load
                do {
                    newcomer = EngineV2NewcomerBox(try await ModelContainerLoading.loadServingContainer(
                        from: modelPath, modelID: modelId, nativeGLM5Load: load))
                } catch let error as GLM5NextArtifactError {
                    // The managed load proved the files are not the verified build
                    // (a SHA-256 mismatch, an incomplete or longer file, a header
                    // or coverage refusal, a change during the load): no
                    // registration or attestation may keep the earlier hash. A
                    // limit or a reused plan says nothing about the files.
                    switch error {
                    case .invalid, .changed: await markWeightHashUnavailable(modelId: modelId)
                    case .limit, .alreadyConsumed: break
                    }
                    throw error
                }
                glmNewcomer = newcomer
            } else {
                newcomer = EngineV2NewcomerBox(try await loadModelContainer(
                    from: modelPath, modelID: modelId))
            }
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }

            // TOCTOU guard: reusable SSD cache participation or a candidate
            // serving profile requires fresh cryptographic reads bracketing
            // the container load. Unlike the old
            // refresh path, neither observation is published until equality is
            // established. A missing observation serves cold; an actual mismatch
            // proves artifact mutation and fails before engine construction or
            // slot installation.
            let modelArtifactSHA256: String?
            let cacheEligibleWeightHash: String?
            if let glmPlan, let glmLoad {
                let verified = try await verifiedGLM5NextWeightHash(load: glmLoad, plan: glmPlan, modelPath: modelPath)
                let verifiedArtifact = try await finalizeReusableSSDLoad(
                    modelId: modelId, preLoad: verified, postLoad: verified, newcomer: newcomer)
                recordVerifiedGLM5NextWeightHash(
                    modelId: modelId, modelPath: modelPath, verified: verified,
                    identitiesBeforeLoad: glmIdentitiesBeforeLoad)
                modelArtifactSHA256 = verifiedArtifact
                cacheEligibleWeightHash = reusableSSDRequested ? verifiedArtifact : nil
            } else if artifactIdentityRequired, let preLoadHash {
                let postLoadHash = try await captureWeightHash(
                    modelId: modelId,
                    modelPath: modelPath,
                    requireFreshCryptographicHash: true)
                let verifiedArtifact = try await finalizeReusableSSDLoad(
                    modelId: modelId,
                    preLoad: preLoadHash,
                    postLoad: postLoadHash,
                    newcomer: newcomer)
                modelArtifactSHA256 = verifiedArtifact
                cacheEligibleWeightHash = reusableSSDRequested ? verifiedArtifact : nil
            } else if let preLoadHash {
                var loadedArtifactHash = preLoadHash.hash
                let postLoadFingerprint = await Task.detached(priority: .utility) {
                    WeightHasher.snapshotFingerprint(snapshotDir: modelPath)
                }.value
                try Task.checkCancellation()
                if preLoadHash.fingerprint == nil
                    || postLoadFingerprint != preLoadHash.fingerprint
                {
                    logger.warning(
                        "Snapshot fingerprint drifted between hash and load for \(modelId) — recomputing weight hash for the bytes actually loaded")
                    let postLoadHash = try await captureFreshCryptographicWeightHash(
                        modelId: modelId,
                        modelPath: modelPath,
                        fingerprint: postLoadFingerprint)
                    await publishWeightHash(modelId: modelId, snapshot: postLoadHash)
                    loadedArtifactHash = postLoadHash.hash
                }
                modelArtifactSHA256 = loadedArtifactHash
                cacheEligibleWeightHash = nil
            } else {
                // A GLM plan always runs the managed load above.
                throw GLM5NextManagedLoadError.managedLoadRequired
            }
            // Hard-fail without Metal (moved from the legacy scheduler's
            // loadModel): CPU inference is not acceptable, and with no
            // legacy engine left this is a load failure, not a log line.
            do {
                _ = try GPUEnforcement.requireMetal()
            } catch {
                let message = "Cannot load model '\(modelId)': \(error)"
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            }
            // Pin MLX's memory ceiling below physical RAM (idempotent). MLX's
            // default (1.5× working set) otherwise allows a jetsam OOM.
            MLXMemoryGuard.configureOnce(log: { limits in
                FileHandle.standardError.write(Data(
                    "[mlx] memory ceiling set: limit=\(limits.memoryLimitBytes / (1024*1024*1024))GB cache=\(limits.cacheLimitBytes / (1024*1024*1024))GB\n".utf8
                ))
            })

            // Target-only sizing snapshot. After assistant load/bind, the slot
            // factory replaces its auxiliary component with the bytes actually
            // retained before final re-slicing and installation.
            let targetSizing: SlotSizingSnapshot
            if let glmServing {
                targetSizing = try glmServing.boundedSizing(await GLM5NextLoadFunnel.sizing(
                    container: newcomer.borrow(), defaultMaxTokens: Self.schedulerDefaultMaxTokens))
                try Self.requireGLM5NextServingGeometry(plan: glmServing, targetSizing: targetSizing)
                mtpPreparation = try await EngineV2SlotFactory.glm5NextInlinePreparation(
                    container: newcomer.borrow(),
                    enabled: mtpPreparation.status.configured && mtpPreparation.status.reason == nil)
                try GLM5NextLoadFunnel.requireNativeMTP(mtpPreparation)
            } else {
                targetSizing = try await newcomer.borrowModel().sizing(
                    modelPath: modelPath, defaultMaxTokens: Self.schedulerDefaultMaxTokens)
            }

            // Weights are resident now (reflected in MLX active/cache), so hand
            // off from the pending-load reservation to the live mlxUsed view —
            // concurrent KV reservations see the weights from here on. (Also
            // released in catch for the error paths above.)
            if let acceptedLoad = pendingLoad, !(await kvBudget.reducePendingLoad(
                acceptedLoad, remainingWeightBytes: extraWeightBytes)) {
                await newcomer.releaseAfterExternalResources()
                throw InferenceError.modelLoadFailed("Model load ownership changed during setup")
            }
            if let interruption = modelLoadInterruption(modelId) {
                await newcomer.releaseAfterExternalResources()
                clearCacheAfterConfirmedNativeOwnership()
                throw interruption
            }

            // Post-load measured-headroom guard: the load gate admitted on an
            // ESTIMATE (estimatedMemoryGb = on-disk × 1.2). Now that the weights
            // are actually resident, check the MEASURED live KV headroom under the
            // cap — if the real footprint exceeded the estimate there may be no
            // room to serve, and keeping the model would just reject every request
            // at the KV gate. Unload + reclaim + reject so the coordinator
            // reroutes, instead of advertising a dead model. Safe to measure here:
            // we're inside the `isLoadingAny` critical section, so MLX usage
            // reflects this load and no concurrent load/unload can race it.
            //
            // Trim the cold-load buffer pool FIRST: a fresh load leaves transient
            // buffers in MLX cacheMemory (no forward pass has trimmed them yet),
            // which the measurement counts as "used" and would false-reject a
            // serveable model. Mirrors evictUntilAvailable / fastAdmissionReject's
            // clearCache-then-measure self-heal.
            clearCacheAfterConfirmedNativeOwnership()
            if !KVHeadroomProbe.hasServeableKVHeadroom(
                activationReserveBytes: resolvedActivationReserveBytes,
                configReserveBytes: resolvedConfigReserveBytes)
            {
                let headroomGb = String(
                    format: "%.1f",
                    Double(KVHeadroomProbe.measuredLiveKVHeadroomBytes(
                        activationReserveBytes: resolvedActivationReserveBytes,
                        configReserveBytes: resolvedConfigReserveBytes)) / (1024.0 * 1024.0 * 1024.0))
                let minGb = String(
                    format: "%.1f", Double(UnifiedMemoryCap.minimumLoadKVBytes) / (1024.0 * 1024.0 * 1024.0))
                // Pre-shrink failure: no grants were mutated, so ordering is
                // moot — but drop the weights promptly all the same.
                await newcomer.releaseAfterExternalResources()
                clearCacheAfterConfirmedNativeOwnership()
                let message = "Model '\(modelId)' loaded but has insufficient KV headroom "
                    + "under the memory cap (\(headroomGb) GB free, need \(minGb) GB to serve) — unloaded"
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            }

            let tokenizer = try await newcomer.borrowModel().tokenizerHandle(
                modelType: modelInfo.modelType, directory: modelPath)

            // ONE ENGINE (v0.7.5): re-slice co-resident KV grants (shrink
            // existing engines to fair shares) and build this model's CBv2
            // engine + bridge with the newcomer's grant. THROWS on any
            // construction failure — refusal telemetry has already fired,
            // existing grants are already restored — and the catch below
            // maps it to a 503 so the coordinator reroutes (and coordinator
            // pushes get `load_model_status: failed`). There is no legacy
            // fallback: a model that cannot build a v2 engine does not load.
            let slotIsVLM = Self.modelIsVLM(at: modelPath, modelID: modelId)
            // The re-slice gate is held across the WHOLE shrink → build →
            // guard → install-slot sequence: a concurrent idle-timeout
            // unload's regrow parked on the gate must not run in the gap
            // between the newcomer's grant being carved out and its slot
            // appearing in `modelSlots` — it would recompute without the
            // newcomer and re-inflate survivors past the fleet budget.
            await acquireResliceGate()
            var slotBuild: EngineV2SlotBuild
            do {
                slotBuild = try await resliceAndBuildEngineV2Bundle(
                    modelId: modelId,
                    modelType: modelInfo.modelType,
                    isVLM: slotIsVLM,
                    modelDirectory: modelPath,
                    newcomer: newcomer,
                    tokenizer: tokenizer,
                    targetSizing: targetSizing,
                    specDecPreparation: mtpPreparation,
                    modelArtifactSHA256: modelArtifactSHA256,
                    cacheEligibleWeightHash: cacheEligibleWeightHash
                )
            } catch let error as InferenceError {
                // Already shaped (e.g. the re-slice floor refusal) — record +
                // rethrow unchanged so loadErrorStatusCode sees the original.
                // The unwind ordering (release newcomer weights → clearCache
                // → restore survivor grants) already ran inside
                // `resliceAndBuildEngineV2Bundle`'s catch, before this one.
                releaseResliceGate()
                clearCacheAfterConfirmedNativeOwnership()
                if case .modelLoadFailed(let message) = error {
                    recordModelLoadError(model: modelId, message: message)
                }
                throw error
            } catch {
                releaseResliceGate()
                if glmPlan != nil, GLM5NextLoadFunnel.isUnproven(error) { throw error }
                clearCacheAfterConfirmedNativeOwnership()
                let message =
                    "Model '\(modelId)' loaded but its v2 engine construction failed: \(error) — unloaded"
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            }
            // Assistant construction has completed. Its bytes are now either
            // live and reflected in MLX, or fully released on fallback.
            // Weight loading has ended, but keep the minimum-KV allowance
            // through post-build checks and any target-only rebuild.
            if let acceptedLoad = pendingLoad {
                await kvBudget.reducePendingLoad(acceptedLoad, remainingWeightBytes: 0)
            }
            var engineBundle = slotBuild.bundle
            var sizing = slotBuild.sizing
            var engineV2Bridge = engineBundle.bridge
            // The re-slice gate is held: an unproven unwind must still release it.
            func unwindHoldingResliceGate() async throws {
                do {
                    try await unwindBuiltSlotAndRegrow(modelId: modelId, bundle: engineBundle, newcomer: newcomer)
                } catch {
                    releaseResliceGate()
                    throw error
                }
            }
            if let glmServing {
                glmBundle = engineBundle
                // Never publish (or rebuild into) an ownerless target-only GLM
                // engine, nor one whose advertised bound cannot be admitted alone.
                var refusal: String?
                if await GLM5NextLoadFunnel.servesWithNativeOwner(engineBundle) {
                    refusal = await Self.glm5NextFullContextRefusal(
                        bridge: engineV2Bridge, context: glmServing.maximumContextLength)
                } else {
                    refusal = GLM5NextCoordinatorServing.describe(GLM5NextManagedLoadError.nativeMTPRequired)
                }
                #if DEBUG
                if let hook = glm5NextPublicationRefusalForTesting {
                    refusal = await hook(engineV2Bridge) ?? refusal
                }
                #endif
                if let refusal {
                    try await unwindHoldingResliceGate()
                    releaseResliceGate()
                    let message = "Model '\(modelId)' (glm5_next) cannot serve: \(refusal) — unloaded"
                    recordModelLoadError(model: modelId, message: message)
                    throw InferenceError.modelLoadFailed(message)
                }
            }

            // Post-BRIDGE measured-headroom re-guard (v0.7.3, kept): engine
            // construction can retain additional load-time memory beyond the
            // weights the check above measured. Gemma VLM slots reuse their
            // directly owned text tower; Qwen adds only a weight-sharing target
            // module. Re-measure so a box whose full load-time footprint leaves no serveable KV
            // unloads and 503s instead of advertising a model whose every
            // request the shared KV gate rejects — the v0.7.2 black-hole shape.
            // BACKEND-AWARE: a PAGED slot's slabs are committed lazily at
            // the pool's FIRST ADMISSION (`.atFirstAdmission`, the D1 fix),
            // NOT at construction — so the measured headroom taken here
            // does not yet include the pool's future residency, and cannot:
            // that deferral is exactly what lets a second model's post-load
            // probe pass beside an idle paged slot. The guard therefore
            // asks two separate questions for paged: is the PLANNED pool
            // itself serveable (`kvBackendPoolBytes()` — construction-fixed
            // page arithmetic, valid whether or not the slabs are resident
            // yet), and does the machine retain the minimum residual
            // headroom on top of what is actually resident now. The
            // conservative physical-capacity policy (pool ≤ ¼ of live
            // headroom at plan time) is what keeps the deferred commitment
            // from later eating the headroom this measurement approved.
            clearCacheAfterConfirmedNativeOwnership()
            var postBridgeServeable = KVHeadroomProbe.postBuildServeable(
                kvBackendKind: engineV2Bridge.kvBackendKind,
                pagedPoolBytes: await engineV2Bridge.kvBackendPoolBytes(),
                activationReserveBytes: resolvedActivationReserveBytes,
                configReserveBytes: resolvedConfigReserveBytes)
            let runtimeMTPActive = await engineV2Bridge.mtpStatusSnapshot().active
            // GLM has no target-only fallback: a failed guard unwinds below.
            if glmPlan == nil, engineBundle.mtpStatus.active,
                !postBridgeServeable || !runtimeMTPActive
            {
                let reason: MTPFallbackReason = runtimeMTPActive
                    ? .assistantPostBuildHeadroom : .engineInactive
                logger.warning(
                    "mtp: model=\(modelId) fallback reason=\(reason.rawValue); rebuilding target-only")
                await engineV2Runtime.unregister(modelId: modelId)
                do { try await GLM5NextRetirement.beforeRelease(engineV2Bridge) }
                catch { releaseResliceGate(); throw error }
                engineBundle.releaseAssistant()
                clearCacheAfterConfirmedNativeOwnership()
                do {
                    slotBuild = try await resliceAndBuildEngineV2Bundle(
                        modelId: modelId,
                        modelType: modelInfo.modelType,
                        isVLM: slotIsVLM,
                        modelDirectory: modelPath,
                        newcomer: newcomer,
                        tokenizer: tokenizer,
                        targetSizing: targetSizing,
                        specDecPreparation: mtpPreparation.fallingBack(reason),
                        modelArtifactSHA256: modelArtifactSHA256,
                        cacheEligibleWeightHash: cacheEligibleWeightHash)
                } catch {
                    // The retry released the target on failure. Recompute from
                    // actual survivor residency, not the first attempt's
                    // assistant-conservative grants.
                    await resliceGrowSurvivorsLocked()
                    releaseResliceGate()
                    clearCacheAfterConfirmedNativeOwnership()
                    let message = "Model '\(modelId)' MTP fallback engine construction failed: \(error) — unloaded"
                    recordModelLoadError(model: modelId, message: message)
                    throw InferenceError.modelLoadFailed(message)
                }
                engineBundle = slotBuild.bundle
                sizing = slotBuild.sizing
                engineV2Bridge = engineBundle.bridge
                clearCacheAfterConfirmedNativeOwnership()
                postBridgeServeable = KVHeadroomProbe.postBuildServeable(
                    kvBackendKind: engineV2Bridge.kvBackendKind,
                    pagedPoolBytes: await engineV2Bridge.kvBackendPoolBytes(),
                    activationReserveBytes: resolvedActivationReserveBytes,
                    configReserveBytes: resolvedConfigReserveBytes)
            }
            if !postBridgeServeable {
                let headroomGb = String(
                    format: "%.1f",
                    Double(KVHeadroomProbe.measuredLiveKVHeadroomBytes(
                        activationReserveBytes: resolvedActivationReserveBytes,
                        configReserveBytes: resolvedConfigReserveBytes)) / (1024.0 * 1024.0 * 1024.0))
                // Retire the bridge, release the newcomer's weights, THEN
                // regrow survivors — in that order (Codex review): regrowing
                // while the aborted newcomer's weights are still resident
                // would let Σ(grants) exceed the true fleet budget. Still
                // holding the re-slice gate; release only after.
                try await unwindHoldingResliceGate()
                releaseResliceGate()
                let message = "Model '\(modelId)' loaded but its engine build left insufficient "
                    + "KV headroom under the memory cap (\(headroomGb) GB free) — unloaded"
                recordModelLoadError(model: modelId, message: message)
                throw InferenceError.modelLoadFailed(message)
            }

            // Slot-level cold-start load time (heartbeat `model_load_time_ms`).
            let loadElapsed = ContinuousClock.now - loadStartedAt
            let loadMs = Double(loadElapsed.components.seconds) * 1000.0
                + Double(loadElapsed.components.attoseconds) / 1e15
            await engineV2Bridge.recordModelLoadTime(ms: Int64(max(0, loadMs.rounded())))

            // A startup stop or an add-on hold can arrive during bridge
            // construction or the timing await above. Never install a new slot
            // then; unwind the bridge and weights under the re-slice gate.
            if let interruption = modelLoadInterruption(modelId) {
                try await unwindHoldingResliceGate()
                releaseResliceGate()
                throw interruption
            }

            guard let installContainer = newcomer.modelContainer else {
                // Unreachable (the box is drained only on failure paths) —
                // defensive so a wiring bug can never leak the re-slice gate
                // and wedge every future load.
                try await unwindHoldingResliceGate()
                releaseResliceGate()
                throw InferenceError.modelLoadFailed(
                    "internal: newcomer container missing at install for '\(modelId)'")
            }
            modelSlots[modelId] = ModelSlot(
                engineBundle: engineBundle,
                modelContainer: installContainer,
                tokenizer: tokenizer,
                sizing: sizing,
                modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash,
                isVLM: slotIsVLM,
                modelType: modelInfo.modelType,
                lastInferenceAt: .now
            )
            if let pendingLoad {
                await kvBudget.finishPendingLoad(pendingLoad)
                if pendingLoadLeases[modelId]?.owner == pendingLoad.owner {
                    pendingLoadLeases.removeValue(forKey: modelId)
                }
            }
            // Newcomer installed — parked regrows now see the full slot set.
            releaseResliceGate()

            syncWarmModelState()
            // Remember the serving set across restarts: the persisted file is
            // the default startup preload plan (ProviderLoop+StartupPreload).
            persistLoadedModelSet()
            recordAutopilotLoadTime(model: modelId, milliseconds: Int64(max(0, loadMs.rounded())))
            logger.info("Model loaded: \(modelId) (\(modelSlots.count) model(s) in memory)")

            try await finishModelLoad(modelID: modelId, deviceActivity: deviceActivity)
        } catch {
            // Keep the load gate through cleanup and survivor-grant restoration.
            if let nativeLoad {
                await finishNativeMiMoLoadFailure(modelID: modelId, load: nativeLoad, error: error)
                throw error
            }
            if glmPlan != nil, GLM5NextLoadFunnel.isUnproven(error) {
                // Keep the real pending lease, loading marker, ownership and
                // activity: no refund, cache clear or survivor regrowth.
                glmOwnership?.retainAfterUnprovenCompletion()
                retainGLMActivity = true
                await GLM5NextLoadFunnel.retainUnprovenLoad(owners: [self], activity: deviceActivity,
                    newcomer: glmNewcomer, bundle: glmBundle, weightBytes: glmWeightBytes)
                isLoadingAny = false
                for waiter in loadingWaiters.removeValue(forKey: modelId) ?? [] { waiter.resume(throwing: error) }
                releaseLoadGateWaiters()
                await syncIdleResidencyHeartbeatSuppression()
                throw error
            }
            if glmPlan != nil, let glmNewcomer { await glmNewcomer.releaseAfterExternalResources() }
            let loadError: any Error = (error as? GLM5NextManagedLoadError).map { glmError -> any Error in
                let message = "Model '\(modelId)' (glm5_next) failed to load: "
                    + GLM5NextCoordinatorServing.describe(glmError)
                recordModelLoadError(model: modelId, message: message)
                return InferenceError.modelLoadFailed(message)
            } ?? error
            // Only this generation's lease can retire its pending allocation.
            if let pendingLoad {
                await kvBudget.finishPendingLoad(pendingLoad)
                if pendingLoadLeases[modelId]?.owner == pendingLoad.owner {
                    pendingLoadLeases.removeValue(forKey: modelId)
                }
            }
            // Release pool buffers a failed load left behind (same wedge as unload).
            clearCacheAfterConfirmedNativeOwnership()
            modelsLoading.remove(modelId)
            // A FAILED load can be the last thing keeping a dropped
            // high-floor id in the basis (advertised entry hard-swapped away
            // mid-load): without a relax here the budget and survivor grants
            // stay pinned at the dead model's floor indefinitely (grant
            // clamps are min(granted, current) — nothing else hands the
            // difference back). No-op when the floor didn't move.
            await refreshActivationReserve()
            await resliceGrowSurvivors()
            isLoadingAny = false
            for waiter in loadingWaiters.removeValue(forKey: modelId) ?? [] {
                waiter.resume(throwing: loadError)
            }
            releaseLoadGateWaiters()
            await syncIdleResidencyHeartbeatSuppression()
            // The load is over (failed): builds deferred behind it are
            // re-offered now — the box's arithmetic is back to pre-load.
            await retryReserveDeferredPrefetches()
            throw loadError
        }
    }

    /// Why a running load must stop before it installs its slot: a stop or
    /// its caller's cancellation (`CancellationError`), or an add-on hold.
    /// Nil while the load may continue.
    private func modelLoadInterruption(_ modelID: String) -> (any Error)? {
        if isShuttingDown || Task.isCancelled { return CancellationError() }
        return addonHoldLoadRefusal(for: modelID)
    }

    /// Hand a completed load to calibration while retaining the transition gate.
    func finishModelLoad(modelID: String, deviceActivity: WholeMacUnboundedActivity) async throws {
        // Publication already committed the resident slot. Caller cancellation
        // must not report a failed load while leaving that usable slot installed.
        // Lifecycle/owner invalidation still prevents releasing success waiters.
        if isShuttingDown { throw CancellationError() }
        guard let expectedBridge = modelSlots[modelID]?.engineV2,
            !modelsUnloading.contains(modelID) else { throw CancellationError() }
        try requireResidentNativeMiMoOwner(modelID)
        // Construction is over, but another prepared load must not enter until
        // the target bridge has had its atomic calibration-start opportunity.
        deviceActivity.finish()
        if startupPreloadTask == nil { await scheduleLoadedModelCalibration(modelID: modelID) }
        if isShuttingDown { throw CancellationError() }
        guard modelSlots[modelID]?.engineV2 === expectedBridge,
            !modelsUnloading.contains(modelID) else { throw CancellationError() }
        try requireResidentNativeMiMoOwner(modelID)
        modelsLoading.remove(modelID)
        isLoadingAny = false
        for waiter in loadingWaiters.removeValue(forKey: modelID) ?? [] {
            waiter.resume()
        }
        releaseLoadGateWaiters()
        await syncIdleResidencyHeartbeatSuppression()
        // A fast target may have retired while the load gate still prevented
        // its callback from scheduling another resident engine.
        if startupPreloadTask == nil { await refreshModelCalibration() }
        // Re-offer desired builds deferred behind this completed load.
        await retryReserveDeferredPrefetches()
        if !Task.isCancelled, !isShuttingDown, !servingDrain.refusing {
            await updateAggregateCapacity()
        }
    }

    // MARK: - Load-gate arithmetic (pure, unit-tested by SpecDecCapacityTests)

    /// The load gate's weight figure (GB): the scan-time snapshot estimate
    /// plus any auxiliary weight bytes the load will make resident OUTSIDE
    /// the snapshot (the MTP drafter — plan D5: scan-time estimates never
    /// include it, so the gate must add it explicitly).
    internal static func loadGateWeightsGb(
        estimatedWeightsGb: Double, extraWeightBytes: UInt64
    ) -> Double {
        estimatedWeightsGb + Double(extraWeightBytes) / 1_073_741_824.0
    }

    /// The pending-load reservation (bytes) for an in-flight load: the
    /// estimated snapshot footprint plus auxiliary weight bytes, saturating.
    /// A non-finite/non-positive estimate contributes nothing (the pre-MTP
    /// behavior), leaving just the auxiliary bytes.
    internal static func pendingLoadReservationBytes(
        estimatedWeightsGb: Double, extraWeightBytes: UInt64
    ) -> UInt64 {
        let weightBytes = estimatedWeightsGb * 1_073_741_824
        guard weightBytes.isFinite, weightBytes > 0 else { return extraWeightBytes }
        if weightBytes >= Double(UInt64.max) { return .max }
        let (sum, overflow) = UInt64(weightBytes).addingReportingOverflow(extraWeightBytes)
        return overflow ? .max : sum
    }

    internal func releaseLoadGateWaiters() {
        let waiters = loadGateWaiters
        loadGateWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if idleResidencyHeartbeatsSuppressed && autopilotCommand == nil && !isLoadingAny {
            Task { [weak self] in
                await self?.syncIdleResidencyHeartbeatSuppression()
            }
        }
    }

    /// Suppresses surviving slots' idle Metal residency heartbeats whenever
    /// an Autopilot command or model load transition owns memory reclamation,
    /// and resumes them cleanly once both clear.
    internal func syncIdleResidencyHeartbeatSuppression() async {
        let suppress = autopilotCommand != nil || isLoadingAny
        guard suppress != idleResidencyHeartbeatsSuppressed else { return }
        idleResidencyHeartbeatSuppressionGeneration &+= 1
        let generation = idleResidencyHeartbeatSuppressionGeneration
        idleResidencyHeartbeatsSuppressed = suppress
        let bridges = modelSlots.values.map(\.engineV2)
        for bridge in bridges {
            await bridge.setIdleResidencyHeartbeatPaused(suppress)
            guard generation == idleResidencyHeartbeatSuppressionGeneration else { return }
        }
    }

    /// Returns when the model's unload ends, or at shutdown. Throws the
    /// unload's failure if it failed, now or before this wait began.
    internal func waitForModelUnload(_ modelId: String) async throws {
        if let failure = failedUnloads[modelId] { throw failure }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            unloadingWaiters[modelId, default: []].append(cont)
        }
    }

    /// Ends an unload that could not prove its engine stopped. The slot stays
    /// resident, charged and in `modelsUnloading` until restart (memory the
    /// engine may still hold is never handed out), so nothing waits for it to
    /// leave: everyone waiting now, and every later wait, gets `failure`.
    internal func failUnload(_ modelId: String, with failure: any Error) {
        logger.error("Unload of \(modelId) failed; it stays resident until the provider restarts: \(failure)")
        failedUnloads[modelId] = failure
        for waiter in unloadingWaiters.removeValue(forKey: modelId) ?? [] { waiter.resume(throwing: failure) }
    }

    @discardableResult
    internal func unloadModel(_ modelId: String, forEviction: Bool = false,
                              revisionUpdate: Bool = false, autopilotCommandId: String? = nil) async -> Bool {
        if !revisionUpdate { await waitForMTPUpgrade(modelId) }
        if forEviction && autopilotProtectsPins && autopilotPinnedModels.contains(modelId) { return false }
        // An idle/eviction candidate may have been captured before the
        // autopilot transaction reserved this box. Only its explicit victims
        // may be removed until the transaction settles.
        if forEviction, let command = autopilotCommand,
           command.commandId != autopilotCommandId { return false }
        // Recheck after the transition wait: staging or new work can begin
        // after the LRU/idle snapshot. Explicit retirement still may unload;
        // its retained target stays charged until preparation/discard ends.
        if forEviction && (isMTPUpgradeTargetRetained(modelId)
            || requestToModel.values.contains(modelId) || hasLocalReservation(modelId)) {
            return false
        }
        if nativeMiMoLoads[modelId] != nil
            || modelSlots[modelId].flatMap({ Self.nativeMiMoLoad(in: $0.modelContainer) }) != nil {
            // Here, not in retireNativeMiMoOwner: a failed native load also
            // retires through it, and must not reset its own refusal count.
            let retired = await retireNativeMiMoOwner(modelID: modelId)
            if retired { selectedModelRecovery.makeAllDue(now: .now) }
            return retired
        }
        if isNemotronSuperSlot(modelId) {
            let retired = await retireNemotronSuperSlot(modelId)
            if retired { selectedModelRecovery.makeAllDue(now: .now) }
            return retired
        }
        // Bind only the bridge, never the whole slot: remove the slot's
        // container and opaque drafter ownership before the cache purge,
        // without extending it through a local. Explicit retirement can leave
        // a separately charged MTP preparation owner until its cleanup.
        guard let engineBundle = modelSlots[modelId]?.engineBundle,
            !modelsUnloading.contains(modelId)
        else { return false }
        let engineV2 = engineBundle.bridge
        let deviceActivity = kvBudget.serviceBudget.beginUnboundedActivity()
        var retainActivity = false
        defer { if !retainActivity { deviceActivity.finish() } }
        let isQwen4 = Qwen4SupportPolicy.isQwen4ModelType(advertisedModels[modelId]?.modelType)
            || Qwen4SupportPolicy.isOwnedModelID(modelId)
        modelsUnloading.insert(modelId)
        // Drop the unloading slot from the published prefix-cache snapshot
        // BEFORE `bridge.shutdown()` closes its checkpoint store so concurrent
        // heartbeats never emit false `.error / .cacheInitFailed / .cacheClosed`.
        publishLoadedPrefixCacheSnapshot()
        // Retire the slot's v2 bridge: unregister so heartbeats/cancellation
        // stop fanning out to it, then drain the engine gracefully (running
        // requests finish, new submissions are rejected).
        await engineV2Runtime.unregister(modelId: modelId)
        do { try await GLM5NextRetirement.beforeRelease(engineV2) }
        catch {
            // The slot stays in modelSlots/modelsUnloading (weights counted,
            // excluded from re-slicing and eviction); charge its KV claim so
            // survivors never regrow into pages the faulted engine may hold,
            // and only then end the waits for it.
            retainActivity = true
            await GLM5NextRetirement.retainUnpublished(engineBundle, with: [self, deviceActivity])
            failUnload(modelId, with: error)
            return false
        }
        engineBundle.releaseAssistant()
        await ModelContainerLoading.releaseExternalResources(in: modelSlots[modelId]?.container)
        // Drops the slot's container and MTP drafter references with the
        // target (the drafter is slot-owned — plan D5 teardown).
        modelSlots.removeValue(forKey: modelId)
        let regrowth = UUID()
        pendingSurvivorRegrowth[regrowth] = modelId
        modelsUnloading.remove(modelId)
        // Leaving residency ends any Autopilot placement now: the awaits below
        // must not let a new request reload an adopted model under it.
        reconcileAutopilotPlacements()
        // Mandatory: freed weights linger in MLX's pool (GPU.cacheMemory), which
        // load-admission counts as used — without this the box 503s every load
        // until restart.
        clearCacheAfterConfirmedNativeOwnership()
        if isQwen4 { qwen4MemoryRetirement = NativeMemoryRetirementWindow() }
        // The unloaded model can no longer run a step: the serving-set floor
        // (advertised ∪ resident) may relax now — BEFORE the survivors regrow,
        // so their new grants are sized against the reserve they'll live under.
        await refreshActivationReserve()
        // Re-slice GROW the survivors: with this model's weights gone the
        // fleet KV budget rises, and the remaining engines take their new
        // fair shares (a lone survivor gets the FULL budget back).
        await resliceGrowSurvivors()
        pendingSurvivorRegrowth.removeValue(forKey: regrowth)
        let waiters = unloadingWaiters.removeValue(forKey: modelId) ?? []
        for waiter in waiters { waiter.resume() }
        syncWarmModelState()
        // A NON-shutdown unload (idle timeout, eviction, retirement) drops the
        // model from the persisted serving set. Shutdown teardown skips this on
        // purpose: a stop/update/restart must remember what was being served so
        // the next boot's startup preload can re-warm it. An add-on hold's
        // temporary unload keeps the set too (`persistLoadedModelSet`).
        if !isShuttingDown {
            persistLoadedModelSet()
        }
        await updateAggregateCapacity()
        logger.info("Unloaded model: \(modelId) (\(modelSlots.count) model(s) remaining)")
        // Room appeared: re-offer desired builds deferred for capacity
        // (their bounded backoff may have expired long before this unload),
        // and check waiting selected models at the next capacity tick.
        await retryReserveDeferredPrefetches()
        selectedModelRecovery.makeAllDue(now: .now)
        return true
    }

    /// Weight-hash observations for only the models currently loaded in memory.
    /// An unavailable hash is represented by an explicit empty value so the
    /// coordinator clears any registration-time hash instead of retaining stale
    /// state. Idle/unloaded advertised models remain absent.
    internal func loadedModelHashesSnapshot() -> [String: String] {
        var result: [String: String] = [:]
        for modelId in modelSlots.keys where !modelsUnloading.contains(modelId) {
            result[modelId] = liveModelHashes[modelId] ?? ""
        }
        return result
    }

    internal func syncWarmModelState() {
        publishModelAutopilotSnapshot()
        let loaded = modelSlots.keys.filter { !modelsUnloading.contains($0) }.sorted()
        state.warmModels = loaded
        let activeSlots = modelSlots.filter { !modelsUnloading.contains($0.key) }
        let inflightModels = Set(requestToModel.values)
        let currentCandidates = activeSlots.filter { inflightModels.contains($0.key) }
        let candidates = currentCandidates.isEmpty ? activeSlots : currentCandidates
        if let mostRecent = candidates.max(by: { $0.value.lastInferenceAt < $1.value.lastInferenceAt }) {
            state.currentModel = mostRecent.key
            state.currentModelHash = liveModelHashes[mostRecent.key]
        } else {
            state.currentModel = nil
            state.currentModelHash = nil
        }
    }

    /// Physical memory (GB) available to LOAD a model. No 0.7 KV-safety discount
    /// here — weights are a known one-time allocation, and the 0.7 runtime
    /// safety is already enforced per request by GlobalKVCacheBudget. Applying it
    /// twice was the double-count that kept capable machines from ever loading a
    /// model they could serve.
    ///
    /// Two OOM-safety clamps make the looser gate sound:
    ///   1. The free figure is clamped to what the OS actually reports available
    ///      (`SystemMemory.availableBytes`), not just `total − MLX.active −
    ///      MLX.cache`, which over-reports whenever the OS/other processes hold
    ///      RAM.
    ///   2. The same process snapshot supplies unmaterialized commitments (C-M),
    ///      so a concurrent load cannot consume bytes promised to live requests
    ///      or count their already materialized backing twice.
    ///
    /// `doctor`'s model-fit check shares the SAME arithmetic via
    /// `ModelLoadAdmission`, so the operator-facing verdict can never drift from
    /// what this method enforces at load time.
    ///
    /// `internal` (not `private`): also the admission probe for the startup
    /// preload (`ProviderLoop+StartupPreload`), which must skip — never evict
    /// for — a preload candidate that doesn't fit.
    internal func availableMemoryGb() async -> Double {
        engineV2SlotHooks?.availableMemoryGb ?? kvBudget.availableForLoadGb()
    }

    /// The activation reserve resolved for the CURRENT serving set —
    /// advertised models UNION resident slots (measured per-model floors, env
    /// raise-only above them —
    /// `UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs:)`).
    /// Computed live so a prefetch-advertised build raises it the moment the
    /// build joins the set. Resident slots are included because a
    /// hard-swapped build leaves `advertisedModels` while its slot keeps
    /// serving in-flight decodes (the lazy drop) — the reserve must keep
    /// covering every model that can still run a step, so the relax lands
    /// only after the retired slot actually unloads.
    var resolvedActivationReserveBytes: UInt64 {
        UnifiedMemoryCap.resolvedActivationReserveBytes(
            // In-flight loads (modelsLoading) are part of the basis: a
            // hard-swap can drop a high-floor model from advertisedModels
            // while its load is still running (it is in neither advertised
            // nor modelSlots during that window), and a relax computed then
            // would size admission and grants below the reserve the model
            // decodes under once it installs.
            // Pending advertisements (a verified prefetch between its
            // reserve push and its insert into advertisedModels) are in
            // the basis too, so a load admitted during that push already
            // sees the raised floor — see `pendingAdvertise`.
            modelIDs: Array(advertisedModels.keys) + Array(modelSlots.keys)
                + Array(modelsLoading) + Array(pendingAdvertise) + Array(nativeMiMoLoads.keys))
    }

    /// Operator reserve (`memory_reserve_gb`) the runtime KV budget carves;
    /// forwarded to the headroom probes so the post-load guard and the KV gate
    /// hold back the same memory.
    var resolvedConfigReserveBytes: UInt64 {
        Self.memoryReserveBytes(forGiB: loopConfig.config.provider.memoryReserveGB)
    }

    /// Headroom (GB) reserved above the weights at load time. Must be at least
    /// the runtime activation reserve + a minimum serveable KV, or the gate would
    /// admit a near-cap model that GlobalKVCacheBudget then rejects every request
    /// for (the old flat 2 GiB was LESS than the 3 GiB activation reserve). Sized
    /// from UnifiedMemoryCap — including the serving set's measured per-model
    /// floor — so the load gate and the runtime KV path agree. Computed, not
    /// stored: the advertised set can change at runtime.
    var loadHeadroomGb: Double {
        Double(UnifiedMemoryCap.loadHeadroomBytes(
            activationReserveBytes: resolvedActivationReserveBytes))
            / (1024.0 * 1024.0 * 1024.0)
    }

    /// Push the reserve resolved for the CURRENT advertised set into the KV
    /// budget actor. Call after every advertised-set mutation — for an ADD,
    /// before the new model can be loaded, so its decode steps never run
    /// against a reserve resolved without it; for a removal it lets the
    /// reserve relax back to the remaining set's floor.
    func refreshActivationReserve() async {
        await pushActivationReserve(resolvedActivationReserveBytes)
    }

    /// Stamp and push a resolved reserve into the KV budget actor. The
    /// epoch increments under ProviderLoop's isolation, so pushes carry the
    /// true mutation order and the budget can discard one that arrives
    /// stale (see `activationReserveEpoch`).
    func pushActivationReserve(_ bytes: UInt64) async {
        let selected = nativeMiMoAllowsReclamation() ? bytes
            : max(bytes, kvBudget.memoryHeadroomSnapshot().activationReserveBytes)
        activationReserveEpoch += 1
        await kvBudget.setActivationReserveBytes(selected, epoch: activationReserveEpoch)
    }

    /// One actor-local eviction snapshot shared by slot-cap, memory-load and
    /// pre-accept admission decisions: every resident model without an
    /// `evictionExclusions` entry. Callers still recheck after suspension;
    /// unloadModel(forEviction:) is the authoritative final gate. An Autopilot
    /// placement hold is created only by a settled operation, which excludes
    /// concurrent loads, so a slot cannot become held after this snapshot.
    internal func evictableModelSlots() -> [String: ModelSlot] {
        let excluded = evictionExclusions()
        return modelSlots.filter { excluded[$0.key] == nil }
    }

    private func reclaimableMemoryGb(
        from slots: [String: ModelSlot], countingRetainedKVSegments: Bool
    ) -> Double {
        Double(reclaimableMemoryBytes(from: slots, countingRetainedKVSegments: countingRetainedKVSegments))
            / 1_073_741_824.0
    }

    /// `evictUntilAvailable`'s feasibility check: whether evicting every
    /// model in `evictable` could raise `availableGb` to `requiredGb`.
    private func evictionCanReach(
        _ requiredGb: Double, from availableGb: Double, evicting evictable: [String: ModelSlot],
        countingRetainedKVSegments: Bool
    ) -> Bool {
        ModelLoadAdmission.evictionCanReach(
            availableGb: availableGb,
            reclaimableGb: reclaimableMemoryGb(
                from: evictable, countingRetainedKVSegments: countingRetainedKVSegments),
            requiredGb: requiredGb)
    }

    /// What unloading `slots` and `releaseReclaimableMemoryForLoad` hand
    /// back: their resident weights, MLX's buffer cache, the RAM-only prefix
    /// tier and, when counted, retained free KV segments. Count those only to decide whether that
    /// release could make room, never once it has run: engines drop them at
    /// their next step, which can outlast the release's wait, and can park
    /// more meanwhile, so only the memory sample taken after the release
    /// shows what it returned. Credit for segments still parked could evict
    /// an idle model for room the load never gets.
    func reclaimableMemoryBytes(
        from slots: [String: ModelSlot], countingRetainedKVSegments: Bool
    ) -> UInt64 {
        let retained = countingRetainedKVSegments ? CBv2RetainedKVSegments.retainedBytes : 0
        let pools = [MLX.Memory.cacheMemory, retained, Int(clamping: kvBudget.memoryOnlyPool.bytesInUse)]
        return (pools + slots.values.map(\.sizing.weightsBytes)).reduce(UInt64(0)) { total, bytes in
            let (sum, overflow) = total.addingReportingOverflow(UInt64(max(0, bytes)))
            return overflow ? .max : sum
        }
    }

    /// Drops what a load reclaims without evicting: the RAM-only prefix tier,
    /// retained free KV segments (engines drop them at their next step; this
    /// waits briefly), then MLX's buffer cache, which device-filled segments
    /// return to.
    func releaseReclaimableMemoryForLoad() async {
        kvBudget.memoryOnlyPool.releaseAll(reason: .load)
        await GlobalKVCacheBudget.releaseRetainedKVSegments()
        clearCacheAfterConfirmedNativeOwnership()
    }

    /// Evict idle models (LRU order) until `requiredGb` is available or
    /// no more idle models remain. Re-checks in-flight state before each
    /// eviction since `await unloadModel` is a suspension point.
    /// Throws if the memory target cannot be met after exhausting evictable models.
    ///
    /// `allowEviction: false` (startup preload) never considers a candidate:
    /// it degrades to a pure availability check (with the clearCache
    /// self-heal) that throws instead of reclaiming — a later preload must
    /// not churn out an earlier one.
    /// `weightsGb` rather than a precomputed requirement: the eviction loop
    /// suspends (memory samples, unloads), and a concurrent verified prefetch
    /// can RAISE the serving-set floor meanwhile — comparing against a
    /// requirement captured before the wait would admit a load the post-load
    /// guard then rejects (accepted-then-503). Resolve the headroom live.
    internal func evictUntilAvailable(
        weightsGb: Double, allowEviction: Bool = true,
        waitForQwen4Retirement: Bool = false, targetModelId: String = ""
    ) async throws {
        if CoResidencyMemoryPolicy.isEnabled() {
            try await evictUntilAvailableWithCoResidency(
                weightsGb: weightsGb, allowEviction: allowEviction,
                waitForQwen4Retirement: waitForQwen4Retirement,
                targetModelId: targetModelId)
            return
        }
        // Busy engines keep the MLX buffer pool (idle-gated sweep) and their
        // retained free KV segments, so drop both once before unloading a
        // resident model for room. Retained segments are eviction credit
        // only until then (`reclaimableMemoryBytes`).
        var releasedForLoad = false
        let releaseBeforeEviction = GlobalKVCacheBudget.busyEnginesKeepReclaimableMemory()
        var tierReleased = false
        while true {
            try Task.checkCancellation()
            if isShuttingDown { throw CancellationError() }
            // Sample FIRST, resolve the requirement AFTER that suspension:
            // the exit decision must compare against the floor as it stands
            // when the sample returns, not as it stood before the await.
            let available = await availableMemoryGb()
            let requiredGb = ModelLoadAdmission.requiredToLoadGb(
                weightsGb: weightsGb, headroomGb: loadHeadroomGb)
            if available >= requiredGb { return }
            // Metal can drop all allocation ownership before macOS returns
            // the physical pages (observed at full-model scale). Only a recent
            // owned Qwen4 retirement (for a Qwen4 load) or Nemotron Super
            // retirement (for any load) enables this bounded retry. Never add
            // guessed reclaimable bytes to the OS sample or relax the gate.
            if waitForQwen4Retirement, let retirement = qwen4MemoryRetirement,
                try await retirement.pauseForRecheck() { continue }
            if let retirement = nemotronSuperMemoryRetirement,
                try await retirement.pauseForRecheck() { continue }
            let evictable = evictableModelSlots()
            // Feasibility BEFORE the first eviction: if even evicting every
            // idle model (plus the reclaimable buffer cache) cannot reach the
            // requirement, refuse now rather than unload a model the box can
            // serve for one it cannot — the #653 32 GB report's "a request
            // for a model I can't serve killed the one I could".
            if allowEviction, !evictable.isEmpty {
                let reclaimableGb = reclaimableMemoryGb(
                    from: evictable, countingRetainedKVSegments: !releasedForLoad && releaseBeforeEviction)
                if !ModelLoadAdmission.evictionCanReach(
                    availableGb: available, reclaimableGb: reclaimableGb, requiredGb: requiredGb)
                {
                    // Idle indexed backing counts against the physical floor,
                    // never as speculative credit. Retry once on a fresh sample.
                    if !releasedForLoad, CBv2RetainedKVSegments.hasReleaseCandidates {
                        releasedForLoad = true
                        await releaseReclaimableMemoryForLoad()
                        continue
                    }
                    let availableText = String(format: "%.1f", available)
                    let requiredText = String(format: "%.1f", requiredGb)
                    let reclaimableText = String(format: "%.1f", reclaimableGb)
                    throw InferenceError.modelLoadFailed(
                        "Insufficient memory (\(availableText) GB free, need \(requiredText) GB) even after "
                            + "evicting every idle model (\(reclaimableText) GB reclaimable) — refusing without evicting"
                            + unevictableResidentsSentence())
                }
            }
            let candidate = allowEviction
                ? evictable.min(by: { $0.value.lastInferenceAt < $1.value.lastInferenceAt })
                : nil

            guard let (modelId, _) = candidate else {
                // Nothing idle to evict — drop the reclaimable pool and resample
                // before failing, so a pool-inflated box isn't refused a load
                // that fits. Same self-heal as fastAdmissionReject.
                if !releasedForLoad { await releaseReclaimableMemoryForLoad() }
                let retried = await availableMemoryGb()
                let retriedRequiredGb = ModelLoadAdmission.requiredToLoadGb(
                    weightsGb: weightsGb, headroomGb: loadHeadroomGb)
                if retried >= retriedRequiredGb { return }
                let available = String(format: "%.1f", retried)
                let required = String(format: "%.1f", retriedRequiredGb)
                throw InferenceError.modelLoadFailed(
                    allowEviction
                        ? "Insufficient memory (\(available) GB free, need \(required) GB) " + noEvictionCandidateClause()
                        : "Insufficient memory (\(available) GB free, need \(required) GB) to load without evicting resident models"
                )
            }
            if !releasedForLoad && releaseBeforeEviction {
                releasedForLoad = true
                await releaseReclaimableMemoryForLoad()
                continue
            }
            // With both rollbacks set the pool is never dropped, but the
            // RAM-only prefix tier still yields before any model does.
            if !tierReleased, kvBudget.memoryOnlyPool.bytesInUse > 0 {
                tierReleased = true
                kvBudget.memoryOnlyPool.releaseAll(reason: .load)
                continue
            }

            logger.info("Evicting idle model \(modelId) to free memory")
            if await unloadModel(modelId, forEviction: true) {
                noteResidencyUnload(modelId, cause: .memory)
            }
        }
    }

    /// Fast, non-mutating pre-accept admission check used by
    /// ``handleInferenceRequest``. Returns `true` only when loading `modelId`
    /// right now is *certain* to fail, so the coordinator can reroute instead
    /// of us accepting-then-failing (which it counts as a provider fault).
    ///
    /// It mirrors the terminal failure points in ``ensureModelLoaded`` /
    /// ``evictUntilAvailable`` WITHOUT loading anything and is deliberately
    /// conservative: anything that *could* succeed (including via eviction of
    /// an idle model) is admitted and left for the post-accept load path.
    /// A model mid-retirement (failed its load self-test; drain and
    /// coordinator un-advertisement in flight) must not accept NEW work —
    /// the 404 the retirement promises only lands after the drain. "slot"
    /// in the message maps to 503 via loadErrorStatusCode: transient, the
    /// coordinator reroutes to a provider whose build passed. Callers
    /// re-invoke this after EVERY actor suspension that precedes a
    /// resident-slot return: the tombstone can land while a request is
    /// parked on a waiter or a memory sample. Checks the durable record
    /// too (`isRefusedByRetirement`): a suspension can span an ENTIRE
    /// retirement, after which the tombstone is gone but the request still
    /// holds the pre-retirement `modelInfo` for the build that failed.
    internal func throwIfRetiring(_ modelId: String) throws {
        try refuseClosingNativeMiMoOwner(modelId)
        try requireResidentNativeMiMoOwner(modelId)
        guard !isRefusedByRetirement(modelId) else {
            throw InferenceError.invalidModelDirectory(
                "Model '\(modelId)' slot is retiring after a failed self-test")
        }
    }

    internal func fastAdmissionReject(modelId: String) async -> Bool {
        if nativeMiMoRefusesRequest(modelId) { return true }
        // Super's slot state refuses its load: a retained fault, and a wedge
        // (resident while the slot retires) until its cooldown ends.
        if nemotronSuperRefusesRequest(modelId) { return true }
        // Mid-retirement (failed self-test, drain in flight): the resident
        // slot LOOKS serviceable but serving it would hand out a build that
        // failed its serving-path self-test — reject fast so the
        // coordinator reroutes now instead of accepting-then-failing.
        // Likewise a RETIRED id whose removal the coordinator has not learned
        // yet (the post-drain reconnect is pending): reject fast rather than
        // accept-then-404 at the advertised guard.
        if isRefusedByRetirement(modelId) {
            return true
        }
        // Already resident — definitely serviceable.
        if modelSlots[modelId] != nil {
            return false
        }

        // Without advertised model info we cannot size the load here; let the
        // post-accept path surface the proper 404 rather than guessing.
        guard let modelInfo = advertisedModels[modelId] else {
            return false
        }
        if NemotronSuperServingPolicy.isServingIdentity(modelID: modelId, modelType: modelInfo.modelType) {
            let certainToFail = await nemotronSuperLoadIsCertainToFail(modelInfo)
            // Its release can suspend: re-check the verdicts above.
            if nativeMiMoRefusesRequest(modelId) || nemotronSuperRefusesRequest(modelId)
                || isRefusedByRetirement(modelId)
            {
                return true
            }
            return modelSlots[modelId] == nil && certainToFail
        }
        // The optional assistant deliberately plays NO role here: it cannot
        // cause a fast rejection (a target that fits must remain loadable and
        // can fall back to plain decode), and this pre-accept path must not
        // touch the spec-dec funnel at all — admission is non-mutating and
        // must not schedule catalog or artifact prefetch work for requests
        // that may be rejected. The accepted load path performs the real
        // preparation (and any prefetch) itself.
        // Sample live memory FIRST — this is the only suspension point in the
        // method (it awaits the KV-budget actor). Reading all the actor-local
        // slot/in-flight state AFTER the await means the decision below is made
        // atomically with respect to this actor: nothing can mutate slots
        // between the reads and the verdict, so there is no TOCTOU window.
        let available = await availableMemoryGb()
        if nativeMiMoRefusesRequest(modelId) { return true }
        // Recompute the requirement after the suspension too: a concurrent
        // verified prefetch can have RAISED the serving-set floor while we
        // awaited memory (measured-only set + unmeasured advertise), and
        // admitting against the stale lower figure is accepted-then-503.
        var requiredGb = ModelLoadAdmission.requiredToLoadGb(
            weightsGb: modelInfo.estimatedMemoryGb,
            headroomGb: loadHeadroomGb)

        // Re-check BOTH verdicts after the suspension: retirement may have
        // begun (reject fast — do not send inference_accepted for a build
        // that failed its self-test), or the model may have been loaded by
        // a concurrent request while we were awaiting memory.
        if isRefusedByRetirement(modelId) {
            return true
        }
        if modelSlots[modelId] != nil {
            return false
        }

        // An idle slot with no in-flight work, unload, or MTP target retention
        // can be eviction credit; check the resulting headroom before rejecting.
        let evictable = evictableModelSlots()
        var hasEvictable = !evictable.isEmpty
        let mayStillReclaim = (Qwen4SupportPolicy.isQwen4ModelType(modelInfo.modelType)
            && qwen4MemoryRetirement?.nextDelay() != nil)
            || nemotronSuperMemoryRetirement?.nextDelay() != nil
        // ...but only if evicting could actually reach the requirement: when
        // even every idle model's weights plus the buffer cache fall short,
        // the load path refuses without evicting (see evictUntilAvailable),
        // so reject fast here and let the coordinator reroute instead of
        // accepting a request that would only fail after the same check.
        // As there, retained free KV segments count only until released:
        // when only they could close the gap, release them and resample.
        var resampleAfterRelease = !hasEvictable
        if available < requiredGb, hasEvictable,
            !evictionCanReach(requiredGb, from: available, evicting: evictable, countingRetainedKVSegments: false)
        {
            resampleAfterRelease = CBv2RetainedKVSegments.hasReleaseCandidates || evictionCanReach(
                requiredGb, from: available, evicting: evictable, countingRetainedKVSegments: true)
            if !resampleAfterRelease, !mayStillReclaim { return true }
        }

        // Not enough free memory and nothing idle to evict, or only retained
        // segments could make room. Release them, drop the reclaimable pool
        // and resample once before rejecting (the wedge self-heal).
        if available < requiredGb && resampleAfterRelease {
            await releaseReclaimableMemoryForLoad()
            let retried = await availableMemoryGb()
            // The retry sample is another suspension: re-resolve the
            // requirement (a concurrent prefetch can have raised the floor)
            // before comparing.
            requiredGb = ModelLoadAdmission.requiredToLoadGb(
                weightsGb: modelInfo.estimatedMemoryGb,
                headroomGb: loadHeadroomGb)
            if isRefusedByRetirement(modelId) {  // retirement began mid-retry
                return true
            }
            if modelSlots[modelId] != nil {  // a concurrent load won the race
                return false
            }
            // What is still parked after the release is no credit.
            let current = evictableModelSlots()
            hasEvictable = !current.isEmpty
            let reachable = hasEvictable
                ? evictionCanReach(
                    requiredGb, from: retried, evicting: current, countingRetainedKVSegments: false)
                : retried >= requiredGb
            if !reachable && !mayStillReclaim {
                return true
            }
        }

        // Mirrors the slot-cap guard in ensureModelLoaded: all slots full and
        // none idle to evict.
        if modelSlots.count >= maxModelSlots && !hasEvictable {
            return true
        }

        return false
    }

    /// Map a model-load failure to an HTTP status code so the coordinator can
    /// react appropriately: transient capacity/memory pressure should reroute
    /// (503) and genuinely missing/unadvertised models are 404; anything else
    /// is treated as a real provider fault (500).
    static func loadErrorStatusCode(for error: any Error) -> UInt16 {
        guard let inferenceError = error as? InferenceError else {
            return 500
        }
        switch inferenceError {
        case .modelLoadFailed:
            // Out-of-memory / eviction failure from evictUntilAvailable —
            // transient capacity pressure, so let the coordinator reroute.
            return 503
        case .invalidModelDirectory(let message):
            let lowered = message.lowercased()
            if lowered.contains("slot") {
                // "All N model slot(s) are active; cannot load ..." — transient
                // capacity, not a fault.
                return 503
            }
            if lowered.contains("not found") || lowered.contains("advertised") {
                // Missing on disk or not in the advertised model list.
                return 404
            }
            return 500
        case .noModelLoaded, .generationFailed, .unsupportedRole:
            return 500
        }
    }

    /// Preserve the three coordinator-visible model-load outcomes without
    /// exposing the underlying load error: missing model (404), transient load
    /// pressure (503), and a genuine provider fault (500).
    static func loadInferenceFailure(for error: any Error) -> InferenceFailure {
        let statusCode = loadErrorStatusCode(for: error)
        let code: InferenceFailureCode
        switch statusCode {
        case 404:
            code = .modelUnavailable
        case 503:
            code = .capacity
        default:
            code = .internalFailure
        }
        return InferenceFailure(
            code: code,
            statusCode: statusCode,
            errorReason: .modelLoad)
    }

    private func loadModelContainer(from directory: URL, modelID: String,
                                    nativeMiMoLoad: MiMoV26ServingLoad? = nil) async throws -> ProviderModelContainer {
        // Vision-language models (config declares `vision_config`) load via
        // VLMModelFactory so image/video requests can run the container's
        // prepare/generate vision path. Their text path still works through the
        // batched engine since VLMModel refines LanguageModel. Shared with the
        // standalone server via `ModelContainerLoading`.
        try await ModelContainerLoading.loadServingContainer(from: directory, modelID: modelID, nativeMiMoLoad: nativeMiMoLoad)
    }

    /// A model is a vision-language model when its `config.json` declares a
    /// `vision_config` and does not opt out with `language_model_only`.
    /// The loader and advertised media capability share one predicate.
    static func modelIsVLM(at directory: URL, modelID: String? = nil) -> Bool {
        ModelScanner.configDeclaresVision(
            at: directory.appendingPathComponent("config.json"), modelID: modelID)
    }

}
