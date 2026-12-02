/// ProviderLoop -- ContinuousBatchingV2 (engine v2) slot wiring.
///
/// v0.7.5 ONE-ENGINE: every model slot serves through a v2 bridge — there
/// is no selection gate and no legacy fallback. At model-load time
/// `ensureModelLoaded` calls `resliceAndBuildEngineV2Bundle`, which:
///
///   1. snapshots every existing slot's CURRENT engine KV grant,
///   2. computes fair-share grants for existing + newcomer against the
///      fleet KV budget (`EngineV2KVSizing.resliceGrants` — a single-model
///      box keeps the FULL budget; ≥2 share ∝ fp16 rate × capped context),
///   3. refuses the load (fail loud, 503) if any share would fall below
///      the serviceability floor,
///   4. SHRINKS existing engines via `updateKVBytesCapacity` (engine-safe:
///      in-flight reservations untouched, new admits fail until drain),
///   5. builds the newcomer's engine + bridge with its grant
///      (`EngineV2Factory.makeBridge`, throwing) — and on ANY throw
///      RESTORES every existing grant exactly before rethrowing,
///   6. applies any grow-side targets and registers the bridge.
///
/// `unloadModel` calls `resliceGrowSurvivors()` after teardown so the
/// remaining slots grow back to their re-sliced shares.

import Foundation
import MLX
import MLXLMCommon
#if canImport(os)
import os
#endif

/// Ownership box for a loading model's container (the "newcomer").
/// `ensureModelLoaded` routes every container access through this box so
/// failure unwinds can drop the LAST strong reference to the weights —
/// `release()` — BEFORE survivor grants are restored or regrown (Codex
/// review): restoring first would let Σ(engine grants) transiently exceed
/// the true fleet budget while the failed newcomer's weights are still
/// resident, over-advertising capacity the shared KV gate then rejects
/// (the gray-box class). NSLock-guarded and `@unchecked Sendable` only so
/// test seams can hand it across the ProviderLoop actor boundary; all
/// production access is ProviderLoop-actor confined.
final class EngineV2NewcomerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _container: ProviderModelContainer?

    init(_ container: MLXLMCommon.ModelContainer) {
        self._container = .autoregressive(container)
    }

    init(_ container: ProviderModelContainer) { self._container = container }

    var modelContainer: ProviderModelContainer? { lock.withLock { _container } }

    func borrowModel() throws -> ProviderModelContainer {
        guard let value = modelContainer else { throw InferenceError.noModelLoaded }
        return value
    }

    /// The container, or nil after `release()`.
    var container: MLXLMCommon.ModelContainer? {
        lock.withLock { _container?.autoregressive }
    }

    /// Transient access for a single call. NEVER bind the result to a
    /// long-lived local — that would keep the weights alive past
    /// `release()` and defeat the unwind ordering.
    func borrow() throws -> MLXLMCommon.ModelContainer {
        guard let container = (lock.withLock { _container?.autoregressive }) else {
            // Only reachable through a wiring bug (use-after-release);
            // maps to 500 via the existing InferenceError handling.
            throw InferenceError.noModelLoaded
        }
        return container
    }

    /// Drop the strong reference to the container. The weights become
    /// reclaimable; pair with `clearCacheAfterConfirmedNativeOwnership()` so the pool
    /// returns their buffers before anything re-reads live residency.
    func release() {
        lock.withLock { _container = nil }
    }

    /// Failed-load/unwind only. A live installed engine must drain before
    /// calling this; successful ownership transfer uses ordinary deinit.
    func releaseAfterExternalResources() async {
        await modelContainer?.releaseExternalResources()
        release()
    }
}

extension ProviderLoop {

    struct EngineV2SlotBuild {
        let bundle: ProviderEngineBundle
        let sizing: SlotSizingSnapshot
    }

    /// Whether any live slot exists. Every slot serves through the v2
    /// engine as of v0.7.5, so this is a plain occupancy check — the
    /// capacity/cancellation hooks use it to skip the runtime actor hop
    /// when nothing is loaded.
    internal var hasEngineV2Slots: Bool {
        !modelSlots.isEmpty
    }

    /// Test hooks for the slot factory (`ProviderLoop+Testing`): replace the
    /// container-derived EOS snapshot and the production engine builder so
    /// unit tests can drive the full wiring path with a scripted
    /// `CBv2Engine` — no model weights, no network. `physicalMemoryBytes`
    /// additionally overrides the machine memory the re-slice budget is
    /// computed from, so grant arithmetic is deterministic in tests.
    struct EngineV2SlotHooks: Sendable {
        /// Environment the prefix-cache gate/budget/carve policy reads
        /// (`DARKBLOOM_PREFIX_CACHE*`). An empty environment selects the SSD
        /// default; scripted test engines suppress real cache construction,
        /// while carve tests inject an explicit RAM-tier environment.
        let environment: [String: String]
        let eosTokenIds: Set<Int>
        let extraEOSTokens: [String]
        let emitTelemetry: (@Sendable (TelemetryEvent) -> Void)?
        /// Machine-memory override for the re-slice fleet budget (nil ⇒
        /// real physical memory).
        let physicalMemoryBytes: UInt64?
        /// Overrides the process-wide GLM retained-owner charge in the fleet
        /// budget (nil ⇒ the live charge), so another test's retained fault
        /// can't shrink a pinned scenario.
        let retainedResidentBytes: UInt64?
        /// Deterministic load-admission sample for eviction integration tests.
        let availableMemoryGb: Double?
        /// Explicit post-build memory sample for scripted recovery tests.
        /// Nil preserves the production probe of current MLX/OS memory.
        let measuredKVHeadroomBytes: UInt64?
        /// Backend kind the hook-built bridge reports per model (default
        /// `.contiguous`). A `.paged` entry makes the bridge apply the
        /// production paged semantics — resize clamps to the scripted
        /// engine's physical `kvBytesBackendCapacity`, no per-request
        /// shared-gate reserve — so mixed paged+contiguous re-slice
        /// orchestration is testable without weights.
        let kvBackendKindByModel: [String: EngineV2KVBackendKind]
        let assistantLoader: (any ProviderMTPAssistantLoading)?
        /// Scripted engine builder: (modelId, kvBytesCapacity) — the second
        /// argument is the RE-SLICED, POST-CARVE admission ceiling the
        /// production path would hand `makeProductionEngine`, exposed so
        /// tests can assert the multi-slot grant + carve derivation without
        /// building a real engine.
        let makeEngine: @Sendable (String, Int) throws -> any CBv2Engine

        init(
            environment: [String: String] = [:],
            eosTokenIds: Set<Int> = [],
            extraEOSTokens: [String] = [],
            emitTelemetry: (@Sendable (TelemetryEvent) -> Void)? = nil,
            physicalMemoryBytes: UInt64? = nil,
            retainedResidentBytes: UInt64? = nil,
            availableMemoryGb: Double? = nil,
            measuredKVHeadroomBytes: UInt64? = nil,
            kvBackendKindByModel: [String: EngineV2KVBackendKind] = [:],
            assistantLoader: (any ProviderMTPAssistantLoading)? = nil,
            makeEngine: @escaping @Sendable (String, Int) throws -> any CBv2Engine
        ) {
            self.environment = environment
            self.eosTokenIds = eosTokenIds
            self.extraEOSTokens = extraEOSTokens
            self.emitTelemetry = emitTelemetry
            self.physicalMemoryBytes = physicalMemoryBytes
            self.retainedResidentBytes = retainedResidentBytes
            self.availableMemoryGb = availableMemoryGb
            self.measuredKVHeadroomBytes = measuredKVHeadroomBytes
            self.kvBackendKindByModel = kvBackendKindByModel
            self.assistantLoader = assistantLoader
            self.makeEngine = makeEngine
        }
    }

    // MARK: - Re-slice orchestration

    /// One existing slot's re-slice bookkeeping: its sizing inputs, its
    /// engine grant BEFORE this re-slice (the restore point), and the
    /// bridge whose ceiling gets updated.
    fileprivate struct ExistingSlotGrant {
        let slot: EngineV2KVSizing.ResliceSlot
        let previousGrant: Int
        let minimumGrantBytes: Int
        let bridge: EngineV2Bridge
    }

    /// Fleet KV budget for a prospective residency set: the unified-memory
    /// cap minus Σ resident weights (ALL slots, including any mid-unload —
    /// their weights are still resident — plus the newcomer's and memory
    /// charged to retained GLM owners outside any slot) and the
    /// reservations Super owners hold beside their grants, minus the
    /// activation reserve, honoring the operator `memory_reserve_gb`.
    /// `activationReserveBytes` overrides the live serving-set reserve for a
    /// PROSPECTIVE set (an advertise-only raise preflight); nil reads live.
    /// `excludingTransientReservations` drops the charges that end on their
    /// own (MTP staging, a native MiMo retirement): the DURABLE budget a
    /// regrow judges an idle unload against.
    func fleetKVBudgetBytes(
        extraWeightBytes: Int,
        activationReserveBytes: UInt64? = nil,
        excludingModelIDs: Set<String> = [],
        quotingAfterRetirementOf: Set<String> = [],
        excludingTransientReservations: Bool = false
    ) -> UInt64 {
        var totalWeights = MTPStagingReservations.adding(
            UInt64(max(0, extraWeightBytes)), excludingTransientReservations ? 0 : mtpStagingBytes)
        for (id, slot) in modelSlots where !excludingModelIDs.contains(id) {
            let (sum, overflow) = totalWeights
                .addingReportingOverflow(UInt64(max(0, slot.sizing.weightsBytes)))
            totalWeights = overflow ? .max : sum
        }
        for (modelID, sizing) in nativeMiMoRetiringSizing
        where !excludingTransientReservations
            && modelSlots[modelID] == nil && !quotingAfterRetirementOf.contains(modelID) {
            let (sum, overflow) = totalWeights.addingReportingOverflow(UInt64(max(0, sizing.weightsBytes)))
            totalWeights = overflow ? .max : sum
        }
        let (withRetainedSuper, superOverflow) = totalWeights.addingReportingOverflow(
            nemotronSuperRetainedWeightBytes)
        totalWeights = superOverflow ? .max : withRetainedSuper
        let (withSuperReservations, reservationOverflow) = totalWeights.addingReportingOverflow(
            nemotronSuperReservedBesideGrantBytes(excludingModelIDs: excludingModelIDs))
        totalWeights = reservationOverflow ? .max : withSuperReservations
        let physical = engineV2SlotHooks?.physicalMemoryBytes
            ?? ProcessInfo.processInfo.physicalMemory
        return UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: physical,
            residentWeightBytes: engineV2SlotHooks?.retainedResidentBytes
                .map { GLM5NextLoadFaultState.saturatingSum([totalWeights, $0]) }
                ?? GLM5NextLoadFaultState.addingRetainedResidentBytes(to: totalWeights),
            // The serving set's resolved reserve, so engine grants carve the
            // same activation floor the load gate and runtime KV gate hold.
            activationReserveBytes: activationReserveBytes ?? resolvedActivationReserveBytes,
            configReserveBytes: Self.memoryReserveBytes(
                forGiB: loopConfig.config.provider.memoryReserveGB))
    }

    /// The prefill lanes, paged decode rows and MTP round work that resident
    /// Super owners hold in the shared budget beside their KV grants. No
    /// grant or heartbeat budget may offer these bytes as KV.
    func nemotronSuperReservedBesideGrantBytes(excludingModelIDs: Set<String> = []) -> UInt64 {
        var total: UInt64 = 0
        for (id, slot) in modelSlots where !excludingModelIDs.contains(id) {
            guard let owner = slot.modelContainer.nemotronSuper else { continue }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(max(0, owner.reservedBesideGrantBytes)))
            total = overflow ? .max : sum
        }
        return total
    }

    /// Preflight for an advertise-only reserve raise (no newcomer slot —
    /// a verified prefetch of an unmeasured model joining a measured set):
    /// true iff every resident slot's re-sliced grant under `reserveBytes`
    /// still clears the serviceability floor. The load path refuses a
    /// newcomer that would strand a co-resident below the floor; a raise
    /// without a newcomer has the same effect on survivors and must be
    /// refused the same way rather than published as a serving set that
    /// disables its own resident models. CALLER HOLDS the re-slice gate
    /// (as the load path does across its own preflight-through-install),
    /// so the slot set cannot move between this check and the re-slice
    /// that follows a passed preflight.
    internal func reserveRaiseKeepsSurvivorsServiceable(
        reserveBytes: UInt64, excludingModelIDs: Set<String> = []
    ) async -> Bool {
        let survivors = await existingSlotGrants(excludingModelId: "", excludingModelIDs: excludingModelIDs)
        guard !survivors.isEmpty else { return true }
        let minimumGrants = Self.minimumGrantBytes(survivors)
        let targets = EngineV2KVSizing.resliceGrants(
            existing: survivors.map(\.slot),
            newcomer: nil,
            fleetKVBudgetBytes: fleetKVBudgetBytes(
                extraWeightBytes: 0, activationReserveBytes: reserveBytes,
                excludingModelIDs: excludingModelIDs),
            minimumGrantBytes: minimumGrants)
        return EngineV2KVSizing.resliceMeetsServiceabilityFloor(targets, minimumGrantBytes: minimumGrants)
    }

    /// Every slot's serviceability floor by model, for `resliceGrants` and
    /// `resliceMeetsServiceabilityFloor`.
    private static func minimumGrantBytes(_ slots: [ExistingSlotGrant]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: slots.map { ($0.slot.modelId, $0.minimumGrantBytes) })
    }

    /// Existing v2 slots eligible for re-slicing: live (not mid-unload)
    /// slots other than `excludingModelId` (a same-id slot present during a
    /// reload is excluded so its weights/grant are not double-counted).
    /// Reads each slot's CURRENT logical admission target PLUS the fixed
    /// prefix-cache budget. This is the exact rollback value after a failed
    /// load. Paged physical claims are tracked separately by
    /// `slotKVBytesClaim()` for fleet accounting and never shrink when this
    /// logical target is re-sliced.
    private func existingSlotGrants(
        excludingModelId: String, excludingModelIDs: Set<String> = []
    ) async -> [ExistingSlotGrant] {
        var existing: [ExistingSlotGrant] = []
        for (slotModelId, slot) in modelSlots
        where slotModelId != excludingModelId && !modelsUnloading.contains(slotModelId)
            && !excludingModelIDs.contains(slotModelId) {
            let currentGrant = await slot.engineV2.resliceAdmissionBytesClaim()
            existing.append(
                ExistingSlotGrant(
                    slot: EngineV2KVSizing.ResliceSlot(
                        modelId: slotModelId,
                        fp16KVBytesPerToken: slot.sizing.fp16KVBytesPerToken,
                        maxContextLength: slot.sizing.maxContextLength),
                    previousGrant: currentGrant,
                    minimumGrantBytes: await slot.engineV2.minimumServiceableGrantBytes(),
                    bridge: slot.engineV2))
        }
        return existing
    }

    /// Acquire the KV-grant re-slice gate (see the `isReslicing` doc in
    /// ProviderLoop.swift): only one grant-mutating section — a load's
    /// re-slice-through-install or an unload's regrow — runs at a time, so
    /// a snapshot of current grants can never go stale under a concurrent
    /// mutation. Internal: `ensureModelLoaded` holds it across the WHOLE
    /// shrink → build → guard → install-slot sequence — releasing at the
    /// end of `resliceAndBuildEngineV2Slot` would let a parked regrow run
    /// in the gap before the newcomer's slot is installed, recompute
    /// without it, and re-inflate the survivors past the fleet budget.
    internal func acquireResliceGate() async {
        while isReslicing {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                resliceGateWaiters.append(cont)
            }
        }
        isReslicing = true
        resliceGateGeneration &+= 1
    }

    internal func releaseResliceGate() {
        isReslicing = false
        let waiters = resliceGateWaiters
        resliceGateWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Re-slice KV grants for the newcomer + existing slots, shrink
    /// existing engines, and build the newcomer's bridge. On ANY throw —
    /// direct serving-model resolution, re-slice floor, or engine construction
    /// — the newcomer's weights are RELEASED (box + clearCache) and only THEN
    /// every existing engine's grant is RESTORED exactly (restoring first
    /// would let Σ(grants) exceed the true fleet budget while the failed
    /// newcomer's weights are still resident).
    /// Returns the bridge, already registered with `engineV2Runtime`.
    /// CALLER HOLDS the re-slice gate (see `acquireResliceGate`), spanning
    /// through slot installation, so a concurrent idle-timeout unload's
    /// regrow cannot interleave with the shrink→build→install sequence
    /// (Σ(grants) ≤ budget holds at every suspension point).
    internal func resliceAndBuildEngineV2Slot(
        modelId: String,
        modelType: String?,
        isVLM: Bool,
        modelDirectory: URL?,
        newcomer newcomerBox: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil
    ) async throws -> EngineV2Bridge {
        let build = try await resliceAndBuildEngineV2Bundle(
            modelId: modelId,
            modelType: modelType,
            isVLM: isVLM,
            modelDirectory: modelDirectory,
            newcomer: newcomerBox,
            tokenizer: tokenizer,
            targetSizing: sizing,
            specDecPreparation: SpecDecPreparation(
                artifact: nil,
                status: .disabled(.configDisabled, configured: false)),
            modelArtifactSHA256: modelArtifactSHA256,
            cacheEligibleWeightHash: cacheEligibleWeightHash)
        return build.bundle.bridge
    }

    /// MTP-aware load funnel. Direct target resolution and assistant load/bind
    /// complete before final sizing and re-slicing, so fallback removes the
    /// prospective assistant charge and active MTP adds it exactly once.
    internal func resliceAndBuildEngineV2Bundle(
        modelId: String,
        modelType: String?,
        isVLM: Bool,
        modelDirectory: URL?,
        newcomer newcomerBox: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        targetSizing: SlotSizingSnapshot,
        specDecPreparation: SpecDecPreparation,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil,
        registerInRuntime: Bool = true
    ) async throws -> EngineV2SlotBuild {
        let nativeLoad = Self.nativeMiMoLoad(in: try newcomerBox.borrowModel())
        try requireNativeMiMoProcessWorkAllowed()
        if nativeLoad != nil, engineV2SlotHooks != nil { throw MiMoV26ServingLoadError.nativeOwnerMismatch }
        var prepared: EngineV2ServingPreparation
        do {
            let slotLogger = logger
            prepared = try await EngineV2SlotFactory.prepareProductionModel(
                modelId: modelId,
                isVLM: isVLM,
                modelDirectory: modelDirectory,
                container: newcomerBox.borrowModel(),
                specDecPreparation: specDecPreparation,
                maximumContextLength: targetSizing.maxContextLength,
                assistantLoader: engineV2SlotHooks?.assistantLoader
                    ?? ProductionProviderMTPAssistantLoader(),
                emitTelemetry: engineV2SlotHooks?.emitTelemetry,
                logInfo: { slotLogger.info($0) },
                logWarning: { slotLogger.warning($0) })
        } catch {
            if nativeLoad != nil { throw error } // real TX owns native unwind
            let failure = await GLM5NextRetirement.validatedFailure(error, retaining: [newcomerBox],
                charging: newcomerBox, residentBytes: GLM5NextLoadFaultState.residentBytes(targetSizing.weightsBytes))
            if GLM5NextLoadFunnel.isUnproven(failure) { throw failure }
            await newcomerBox.releaseAfterExternalResources()
            clearCacheAfterConfirmedNativeOwnership()
            throw failure
        }
        // Prepare-stage fail-open (artifact revalidation, assistant load, or
        // bind failure): the drafter never became resident, so drop its share
        // of the caller's pending-load reservation NOW instead of holding
        // phantom bytes against co-resident admission through the re-slice
        // and engine build. The re-slice floor fallback below already does
        // exactly this for its own fail-open.
        if prepared.assistant == nil, specDecPreparation.artifact != nil {
            if let pendingLoad = pendingLoadLeases[modelId] {
                await kvBudget.reducePendingLoad(pendingLoad, remainingWeightBytes: 0)
            }
        }
        var sizing = targetSizing.replacingAuxiliaryWeightBytes(
            prepared.assistantBytes)
        let existing = await existingSlotGrants(excludingModelId: modelId)
        let newcomer = EngineV2KVSizing.ResliceSlot(
            modelId: modelId,
            fp16KVBytesPerToken: sizing.fp16KVBytesPerToken,
            maxContextLength: sizing.maxContextLength)
        let minimumGrants = Self.minimumGrantBytes(existing)
        var fleetBudget = fleetKVBudgetBytes(extraWeightBytes: sizing.weightsBytes)
        var targets = EngineV2KVSizing.resliceGrants(
            existing: existing.map(\.slot),
            newcomer: newcomer,
            fleetKVBudgetBytes: fleetBudget,
            minimumGrantBytes: minimumGrants)

        // Serviceability floor (fail loud): a slice that would leave ANY
        // slot below the minimum serveable grant is refused outright —
        // thrashing every co-resident model below serviceability serves
        // no one. ERROR telemetry + 503 (the coordinator reroutes).
        if !EngineV2KVSizing.resliceMeetsServiceabilityFloor(
            targets, minimumGrantBytes: minimumGrants), prepared.assistant != nil,
            !prepared.requiresGLM5NextNativeMTP
        {
            logger.warning(
                "mtp: model=\(modelId) fallback reason="
                    + "\(MTPFallbackReason.assistantResliceFloor.rawValue); "
                    + "retrying target-only before refusing the load")
            prepared.assistant?.release()
            prepared = try prepared.fallingBack(.assistantResliceFloor)
            sizing = targetSizing.replacingAuxiliaryWeightBytes(0)
            if let pendingLoad = pendingLoadLeases[modelId] {
                await kvBudget.reducePendingLoad(pendingLoad, remainingWeightBytes: 0)
            }
            clearCacheAfterConfirmedNativeOwnership()
            fleetBudget = fleetKVBudgetBytes(extraWeightBytes: sizing.weightsBytes)
            targets = EngineV2KVSizing.resliceGrants(
                existing: existing.map(\.slot),
                newcomer: newcomer,
                fleetKVBudgetBytes: fleetBudget,
                minimumGrantBytes: minimumGrants)
        }
        kvBudget.memoryOnlyPool.updateBudget(fleetKVHeadroomBytes: fleetBudget)
        guard EngineV2KVSizing.resliceMeetsServiceabilityFloor(
            targets, minimumGrantBytes: minimumGrants)
        else {
            let floorGb = String(
                format: "%.1f",
                Double(EngineV2KVSizing.minimumServiceableGrantBytes) / (1024 * 1024 * 1024))
            let message = "loading '\(modelId)' would leave a model without its fixed request "
                + "workspace, admission watermark and \(floorGb) GB minimum KV allowance "
                + "(fleet KV budget \(fleetBudget) B across \(existing.count + 1) slots) — refused"
            EngineV2Factory.emitRefusalTelemetry(
                modelId: modelId,
                reason: .resliceFloor,
                error: nil,
                emitTelemetry: engineV2SlotHooks?.emitTelemetry)
            // Pre-shrink refusal: no grants were mutated, but drop the
            // newcomer's weights promptly so live residency reflects the
            // refusal before the caller's error handling runs.
            if nativeLoad != nil { throw InferenceError.modelLoadFailed(message) }
            prepared.assistant?.release()
            await newcomerBox.releaseAfterExternalResources()
            clearCacheAfterConfirmedNativeOwnership()
            throw InferenceError.modelLoadFailed(message)
        }

        // Phase 1 — SHRINKS first, so Σ(ceilings) never exceeds the fleet
        // budget at any instant. Engine-side shrink semantics: in-flight
        // reservations untouched; new reserves fail until the pool drains.
        let reslice = NewcomerReslice(grantBytes: targets[modelId] ?? 0, existing: existing, targets: targets)
        await shrinkSurvivors(reslice)

        // Phase 2 — build the newcomer with its grant. Restore-on-throw,
        // in the Codex-review order: (1) release the newcomer's weights,
        // (2) clearCache so the pool returns their buffers, (3) grow every
        // shrunk engine back to its exact previous grant. Restoring before
        // the weights are gone would let Σ(grants) exceed the true fleet
        // budget for as long as the failed container stayed resident.
        // `borrow()` is evaluated inline so the container reference lives
        // only for the duration of the call — by the time this catch runs,
        // the box holds the last strong reference and `release()` frees it.
        let bundle: ProviderEngineBundle
        do {
            bundle = try await makeEngineV2BundleForSlot(
                modelId: modelId,
                modelType: modelType,
                isVLM: isVLM,
                modelDirectory: modelDirectory,
                container: newcomerBox.borrowModel(),
                tokenizer: tokenizer,
                sizing: sizing,
                kvBytesCapacity: reslice.grantBytes,
                specDecPreparation: specDecPreparation,
                preparedModel: prepared,
                modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash,
                registerInRuntime: registerInRuntime)
        } catch {
            if nativeLoad != nil { throw error } // no release, Void proof, or speculative restore
            var owners: [AnyObject] = [newcomerBox]
            if let assistant = prepared.assistant { owners.append(assistant) }
            // Unproven: survivors stay shrunk; the newcomer's weights and grant stay charged.
            let failure = await GLM5NextRetirement.validatedFailure(error, retaining: owners,
                charging: newcomerBox,
                residentBytes: GLM5NextLoadFaultState.residentBytes(sizing.weightsBytes, targets[modelId] ?? 0))
            if GLM5NextLoadFunnel.isUnproven(failure) { throw failure }
            prepared.assistant?.release()
            await newcomerBox.releaseAfterExternalResources()
            clearCacheAfterConfirmedNativeOwnership()
            await restoreNewcomerReslice(reslice)
            throw failure
        }

        // Phase 3 — grow-side targets (rare on load: the budget shrank, so
        // proportional shares shrink too; kept for self-healing when a
        // previous state left a slot under-granted).
        await completeNewcomerReslice(reslice)
        if bundle.bridge.isGLM5NextManaged {
            await bundle.bridge.installGLMSoloGrant { [weak self] in await self?.glmSoloGrant(for: modelId) }
        }
        return EngineV2SlotBuild(bundle: bundle, sizing: sizing)
    }

    func glmSoloGrant(for id: String) -> UInt64? {
        // MiMo moves its weights out of the slot and into retiring sizing before
        // it waits for the native owner. Only the hypothetical quote may omit
        // them, and only while successful retirement remains possible.
        let retiring = nativeMiMoRegistry.hasRetainedFault ? Set<String>() : Set(nativeMiMoRetiringSizing.keys)
        let peers = Set(modelSlots.keys).union(modelsLoading).union(retiring)
            .union(pendingSurvivorRegrowth.values).subtracting([id])
        guard modelSlots[id] != nil, !peers.isEmpty else { return nil }
        return fleetKVBudgetBytes(extraWeightBytes: 0, excludingModelIDs: peers,
            quotingAfterRetirementOf: peers.intersection(retiring))
    }

    /// A newcomer's re-sliced grant with every survivor's target and restore
    /// point: built by `resliceAndBuildEngineV2Bundle`, or by
    /// `resliceShrinkingForNewcomer` for an engine its own owner builds.
    struct NewcomerReslice {
        let grantBytes: Int
        fileprivate let existing: [ExistingSlotGrant]
        fileprivate let targets: [String: Int]
    }

    /// Phase 1 of `resliceAndBuildEngineV2Bundle` for an owner-built engine
    /// (the managed Super load): refuse a slice leaving any slot below its
    /// floor, else shrink survivors and return the newcomer's grant. CALLER
    /// HOLDS the re-slice gate through installation and calls
    /// `completeNewcomerReslice` or, once a failed newcomer's memory is
    /// released, `restoreNewcomerReslice`.
    internal func resliceShrinkingForNewcomer(
        modelId: String, weightBytes: Int, fp16KVBytesPerToken: Int, maxContextLength: Int
    ) async throws -> NewcomerReslice {
        let existing = await existingSlotGrants(excludingModelId: modelId)
        let minimumGrants = Self.minimumGrantBytes(existing)
        let fleetBudget = fleetKVBudgetBytes(extraWeightBytes: weightBytes)
        let targets = EngineV2KVSizing.resliceGrants(
            existing: existing.map(\.slot),
            newcomer: .init(modelId: modelId, fp16KVBytesPerToken: fp16KVBytesPerToken,
                            maxContextLength: maxContextLength),
            fleetKVBudgetBytes: fleetBudget,
            minimumGrantBytes: minimumGrants)
        guard EngineV2KVSizing.resliceMeetsServiceabilityFloor(targets, minimumGrantBytes: minimumGrants)
        else {
            EngineV2Factory.emitRefusalTelemetry(modelId: modelId, reason: .resliceFloor, error: nil,
                emitTelemetry: engineV2SlotHooks?.emitTelemetry)
            throw InferenceError.modelLoadFailed("loading '\(modelId)' would leave a model below its "
                + "serviceable KV grant (fleet KV budget \(fleetBudget) B across \(existing.count + 1) slots) — refused")
        }
        let reslice = NewcomerReslice(grantBytes: targets[modelId] ?? 0, existing: existing, targets: targets)
        await shrinkSurvivors(reslice)
        return reslice
    }

    /// Phase 1: shrink-side targets, before the newcomer allocates.
    private func shrinkSurvivors(_ reslice: NewcomerReslice) async {
        for entry in reslice.existing {
            if let target = reslice.targets[entry.slot.modelId], target < entry.previousGrant {
                await entry.bridge.updateKVBytesCapacity(target)
            }
        }
    }

    /// Phase 3 after the newcomer's slot is installed: grow-side targets.
    internal func completeNewcomerReslice(_ reslice: NewcomerReslice) async {
        for entry in reslice.existing {
            if let target = reslice.targets[entry.slot.modelId], target > entry.previousGrant {
                guard nativeMiMoAllowsReclamation() else { break }
                await entry.bridge.updateKVBytesCapacity(target)
            }
        }
    }

    /// The newcomer failed and its memory is released (or retained in the
    /// fleet budget): every survivor gets back its exact previous grant.
    internal func restoreNewcomerReslice(_ reslice: NewcomerReslice) async {
        for entry in reslice.existing {
            guard nativeMiMoAllowsReclamation() else { break }
            await entry.bridge.updateKVBytesCapacity(entry.previousGrant)
        }
    }

    /// Failure unwind AFTER a successful bridge build (the post-bridge
    /// headroom guard): retire the bridge, RELEASE the aborted newcomer's
    /// weights, and only then regrow the survivors — in that order (Codex
    /// review), so the regrow's fleet budget reflects true residency and
    /// Σ(grants) never exceeds it. Caller holds the re-slice gate.
    /// An unproven GLM retirement retains the bundle and newcomer and THROWS:
    /// no weight release, cache clear or regrowth may follow it.
    internal func unwindBuiltSlotAndRegrow(
        modelId: String,
        bundle: ProviderEngineBundle,
        newcomer: EngineV2NewcomerBox
    ) async throws {
        if let container = newcomer.modelContainer, Self.nativeMiMoLoad(in: container) != nil {
            // Native callers must leave the setup operation/task and use the
            // actual transaction path; generic unwind is not native authority.
            return
        }
        await engineV2Runtime.unregister(modelId: modelId)
        do { try await GLM5NextRetirement.beforeRelease(bundle.bridge) }
        catch {
            GLM5NextLoadFaultState.retain([bundle, newcomer])
            throw GLM5NextManagedLoadError.retirementUnproven
        }
        bundle.releaseAssistant()
        await newcomer.releaseAfterExternalResources()
        clearCacheAfterConfirmedNativeOwnership()
        await resliceGrowSurvivorsLocked()
    }

    /// Compatibility overload for target-only tests.
    internal func unwindBuiltSlotAndRegrow(
        modelId: String,
        bridge: EngineV2Bridge,
        newcomer: EngineV2NewcomerBox
    ) async throws {
        try await unwindBuiltSlotAndRegrow(
            modelId: modelId,
            bundle: ProviderEngineBundle(targetOnly: bridge),
            newcomer: newcomer)
    }

    /// Grow the surviving slots back to their re-sliced shares after an
    /// unload (a lone survivor gets the FULL fleet budget back). Gated: a
    /// regrow queued behind an in-flight load's re-slice-through-install
    /// recomputes AFTER it, over the then-current slots, so the two can
    /// never interleave.
    internal func resliceGrowSurvivors() async {
        await acquireResliceGate()
        defer { releaseResliceGate() }
        await resliceGrowSurvivorsLocked()
    }

    /// Regrow body — caller holds the re-slice gate. Victims go to ceiling 0
    /// first, then every shrink, then the grows: before the grows Σ never
    /// rises above its start (a restored victim gets back exactly its
    /// previous grant), and a completed plan ends within the budget. A victim that
    /// turned busy (skipped before its ceiling 0, or restored after it) means
    /// the pass applies no grow, since its targets assumed that victim's
    /// bytes freed; one re-plan follows. Used directly by
    /// `ensureModelLoaded`'s post-bridge-guard failure path, which already
    /// holds the gate. The floors keep a slot a load funded to its floor from
    /// being shrunk back below it.
    internal func resliceGrowSurvivorsLocked() async {
        // Host memory: the RAM-only tier follows the serving set whatever native MiMo owns.
        kvBudget.memoryOnlyPool.updateBudget(fleetKVHeadroomBytes: fleetKVBudgetBytes(extraWeightBytes: 0))
        guard nativeMiMoAllowsReclamation() else { return }
        // One read of the idle-unload switch for the whole regrow.
        let allowIdleVictims = regrowIdleUnloadEnabled
        // Victims that turned busy: never chosen again in this regrow.
        var kept: Set<String> = []
        // The plan, then at most ONE re-plan, and only if a victim turned busy.
        for pass in 0..<2 {
            let survivors = await existingSlotGrants(excludingModelId: "", excludingModelIDs: regrowPendingUnload)
            guard nativeMiMoAllowsReclamation() else { return }
            guard !survivors.isEmpty else { return }
            let fleetBudget = fleetKVBudgetBytes(extraWeightBytes: 0)
            let durableBudget = fleetKVBudgetBytes(extraWeightBytes: 0, excludingTransientReservations: true)
            let exclusions = evictionExclusions()
            let slots = survivors.map {
                regrowSlot($0, exclusions: exclusions[$0.slot.modelId] ?? [], kept: kept.contains($0.slot.modelId))
            }
            let plan = EngineV2KVSizing.regrowPlan(
                survivors: slots, fleetKVBudgetBytes: fleetBudget, durableFleetKVBudgetBytes: durableBudget,
                allowIdleVictims: allowIdleVictims)
            var queued: Set<String> = []
            var missed: Set<String> = []
            for victim in plan.victims {
                guard let entry = survivors.first(where: { $0.slot.modelId == victim }) else { continue }
                // Still idle by this loop's own state, read with no await
                // before the insert (admission refuses it from the insert on).
                guard regrowVictimIsIdle(victim) else {
                    missed.insert(victim)
                    continue
                }
                regrowPendingUnload.insert(victim)
                await entry.bridge.updateKVBytesCapacity(0)
                #if DEBUG
                if let hold = regrowHoldForTesting { await hold(.victimAtZero(victim)) }
                #endif
                // The witness at ceiling 0: no work on the bridge, its own
                // internal work included, and none by this loop's state.
                guard await entry.bridge.activeRequestCount() == 0, regrowVictimIsIdle(victim) else {
                    await entry.bridge.updateKVBytesCapacity(entry.previousGrant)
                    regrowPendingUnload.remove(victim)
                    missed.insert(victim)
                    logger.warning("regrow: \(victim) had work at ceiling 0; its grant is restored")
                    continue
                }
                logger.info("regrow: unloading idle \(victim): the survivors' floors exceed the durable fleet KV budget")
                queueRegrowUnload(victim)
                queued.insert(victim)
            }
            let staying = survivors.filter { !queued.contains($0.slot.modelId) }
            if missed.isEmpty {
                recordRegrowShortfall(plan, fleetBudget: fleetBudget)
                await applyRegrowTargets(plan, to: staying, grows: true)
                return
            }
            // The targets assumed the missed victims' bytes were freed:
            // shrinks only, then the one re-plan.
            await applyRegrowTargets(plan, to: staying.filter { !missed.contains($0.slot.modelId) },
                grows: false)
            kept.formUnion(missed)
            if pass == 0 {
                logger.info("regrow: \(missed.sorted().joined(separator: ", ")) turned busy; re-planning without them as victims")
                #if DEBUG
                if let hold = regrowHoldForTesting { await hold(.replan) }
                #endif
                continue
            }
            // The re-plan missed too: the switch-off split of the rest, which
            // assumes nothing is freed, over their LIVE grants, re-read after
            // the shrinks, so every comparison is against the grant in force.
            let live = await existingSlotGrants(excludingModelId: "", excludingModelIDs: regrowPendingUnload)
            guard nativeMiMoAllowsReclamation(), !live.isEmpty else { return }
            let liveBudget = fleetKVBudgetBytes(extraWeightBytes: 0)
            // No victims in this split, so every tier is `.never` (`kept`).
            let off = EngineV2KVSizing.regrowPlan(
                survivors: live.map { regrowSlot($0, exclusions: [], kept: true) },
                fleetKVBudgetBytes: liveBudget,
                durableFleetKVBudgetBytes: fleetKVBudgetBytes(extraWeightBytes: 0, excludingTransientReservations: true),
                allowIdleVictims: false)
            recordRegrowShortfall(off, fleetBudget: liveBudget)
            await applyRegrowTargets(off, to: live, grows: true)
            return
        }
    }

    /// A completed plan's shortfall, kept for tests and named in one log line.
    private func recordRegrowShortfall(_ plan: EngineV2KVSizing.RegrowPlan, fleetBudget: UInt64) {
        lastRegrowShortfallBytes = plan.shortfallBytes
        if let shortfall = plan.shortfallBytes {
            logger.warning("regrow: survivors fall \(shortfall) bytes short of their floors within the "
                + "\(fleetBudget)-byte fleet KV budget; kept at the re-slice split")
        }
    }

    /// A plan's targets for `entries`: every shrink first, so Σ only falls
    /// until they're all in; then, with `grows`, the grows.
    private func applyRegrowTargets(
        _ plan: EngineV2KVSizing.RegrowPlan, to entries: [ExistingSlotGrant], grows: Bool
    ) async {
        for entry in entries {
            if let target = plan.targets[entry.slot.modelId], target < entry.previousGrant {
                await entry.bridge.updateKVBytesCapacity(target)
            }
        }
        guard grows else { return }
        for entry in entries {
            if let target = plan.targets[entry.slot.modelId], target > entry.previousGrant {
                guard nativeMiMoAllowsReclamation() else { break }
                await entry.bridge.updateKVBytesCapacity(target)
            }
        }
    }

    /// A regrow victim is still idle by this loop's own state: resident, with
    /// no eviction exclusion (no request, local request, pin, hold, unload or
    /// assistant upgrade).
    private func regrowVictimIsIdle(_ modelId: String) -> Bool {
        modelSlots[modelId] != nil && evictionExclusions()[modelId] == nil
    }

    /// One survivor as the regrow plan sees it: its load-time LRU signal and
    /// which victim tier its eviction exclusions put it in (`kept`: a victim
    /// that turned busy earlier in this regrow, never chosen again).
    private func regrowSlot(
        _ entry: ExistingSlotGrant, exclusions: [EvictionExclusionReason], kept: Bool
    ) -> EngineV2KVSizing.RegrowSlot {
        let slot = modelSlots[entry.slot.modelId]
        let lastUsed = slot?.lastInferenceAt ?? .now
        let tier: EngineV2KVSizing.RegrowVictimTier = kept || !exclusions.allSatisfy(\.isServing)
            ? .never : exclusions.isEmpty ? .idle : .inFlightOnly
        return .init(slot: entry.slot, previousGrant: entry.previousGrant, floor: entry.minimumGrantBytes,
            lastUsed: lastUsed, loadedAt: slot?.loadedAt ?? lastUsed, tier: tier)
    }

    /// The coordinator admission's refusal of a model a regrow is unloading:
    /// synchronous, before the request is registered, in the MTP drain's
    /// model-scoped form (capacity / 503 / slot_state).
    internal func rejectIfRegrowUnloading(
        modelId: String, requestId: String, send: SendHandle,
        lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer
    ) -> Bool {
        guard regrowPendingUnload.contains(modelId) else { return false }
        lookupReceiptFinalizer.sendTerminal(
            .inferenceError(requestId: requestId,
                failure: CapacityRejectionEnrichment.enrich(
                    InferenceFailure(code: .capacity, statusCode: 503),
                    modelId: modelId, published: state.publishedCapacity,
                    fallbackReason: .slotState),
                profile: inflightProfiles[requestId]),
            fallbackFailure: .capacity, send: send)
        return true
    }

    /// A regrow victim's unload runs outside the re-slice gate (its own
    /// closing regrow takes the gate). If it doesn't unload (a pin or a
    /// command raced in), the mark clears and one regrow re-plans.
    private func queueRegrowUnload(_ modelId: String) {
        regrowUnloadTasks.append(Task { [weak self] in await self?.runRegrowUnload(modelId) })
    }

    private func runRegrowUnload(_ modelId: String) async {
        while regrowUnloadHeld { try? await Task.sleep(for: .milliseconds(5)) }
        let unloaded = await unloadModel(modelId, forEviction: true)
        regrowPendingUnload.remove(modelId)
        if !unloaded {
            logger.warning("regrow: \(modelId) was not unloaded; re-planning the regrow")
            await resliceGrowSurvivors()
        }
    }

    // MARK: - Bridge construction

    /// Build + register the v2 bridge for a freshly-loaded model slot with
    /// an already-computed KV grant. THROWS on construction failure (the
    /// factory emits the ERROR `engine_v2_refusal` event first) — the
    /// caller unloads and maps to 503. There is no legacy path.
    ///
    /// VLM slots: Gemma 4 serves its directly owned MLXLLM text tower; Qwen
    /// serves the extracted weight-sharing target. Media prefills use
    /// `EngineV2VisionPrefill` (construction failures refuse loudly with 503;
    /// see `MultiModelBatchSchedulerEngine.streamChatCompletion`).
    ///
    /// On success the bridge is registered with `engineV2Runtime` BEFORE the
    /// caller installs the slot, so a request routed the instant the slot
    /// appears already has working capacity/cancel fan-out.
    internal func makeEngineV2BundleForSlot(
        modelId: String,
        modelType: String?,
        isVLM: Bool = false,
        modelDirectory: URL? = nil,
        container: ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        kvBytesCapacity: Int,
        specDecPreparation: SpecDecPreparation,
        preparedModel: EngineV2PreparedModel?,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil,
        registerInRuntime: Bool = true,
        requestedKVBytesCapacity: Int? = nil
    ) async throws -> ProviderEngineBundle {
        try await makeEngineV2BundleForSlot(
            modelId: modelId, modelType: modelType, isVLM: isVLM, modelDirectory: modelDirectory,
            container: .autoregressive(container), tokenizer: tokenizer, sizing: sizing,
            kvBytesCapacity: kvBytesCapacity, specDecPreparation: specDecPreparation,
            preparedModel: preparedModel.map(EngineV2ServingPreparation.autoregressive),
            modelArtifactSHA256: modelArtifactSHA256,
            cacheEligibleWeightHash: cacheEligibleWeightHash, registerInRuntime: registerInRuntime,
            requestedKVBytesCapacity: requestedKVBytesCapacity)
    }

    internal func makeEngineV2BundleForSlot(
        modelId: String,
        modelType: String?,
        isVLM: Bool = false,
        modelDirectory: URL? = nil,
        container: ProviderModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        kvBytesCapacity: Int,
        specDecPreparation: SpecDecPreparation,
        preparedModel: EngineV2ServingPreparation?,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil,
        registerInRuntime: Bool = true,
        requestedKVBytesCapacity: Int? = nil
    ) async throws -> ProviderEngineBundle {
        let maxConcurrent = engineV2MaxConcurrent(forModel: modelId)
        try requireNativeMiMoProcessWorkAllowed()
        if Self.nativeMiMoLoad(in: container) != nil, engineV2SlotHooks != nil {
            throw MiMoV26ServingLoadError.nativeOwnerMismatch
        }

        // Assembly is shared with the standalone server via
        // `EngineV2SlotFactory` (one construction path, no drift) —
        // including encrypted SSD offload construction. SSD caching does
        // not carve the slot's live KV grant. The test hooks, when installed, replace
        // the container-derived EOS snapshot and the production engine
        // builder so unit tests can drive the wiring with a scripted
        // `CBv2Engine` — no weights, no container reads; the hooks path
        // has no reusable SSD cache instance.
        let bundle: ProviderEngineBundle
        if let hooks = engineV2SlotHooks {
            let hookBuilder = hooks.makeEngine
            let bridge = try EngineV2Factory.makeBridge(
                modelId: modelId,
                tokenizer: tokenizer,
                eosTokenIds: hooks.eosTokenIds,
                extraEOSTokens: hooks.extraEOSTokens,
                defaultMaxTokens: sizing.defaultMaxTokens,
                maxConcurrentRequests: maxConcurrent,
                prefillDeadlineMode:
                    loopConfig.config.backend.prefillDeadlineMode,
                kvBytesPerToken: sizing.fp16KVBytesPerToken,
                kvBudget: kvBudget,
                emitTelemetry: hooks.emitTelemetry,
                makeEngine: {
                    // Scripted hook engines default to contiguous semantics
                    // (per-request shared-gate reserves, resize-in-place
                    // re-slice); a per-model `.paged` entry opts into the
                    // production paged bridge semantics for mixed-backend
                    // re-slice tests.
                    EngineV2Factory.ProductionBuild(
                        engine: try hookBuilder(modelId, kvBytesCapacity),
                        fixedRequestBytes: 0,
                        kvBackendKind: hooks.kvBackendKindByModel[modelId] ?? .contiguous,
                        kvBackendFallbackReason: nil)
                })
            let status = preparedModel?.mtpStatus ?? specDecPreparation.status
            await bridge.configureMTPStatus(status, metricsInterval: registerInRuntime ? .seconds(60) : .zero)
            bundle = ProviderEngineBundle(
                bridge: bridge,
                assistant: preparedModel?.assistant,
                assistantBytes: status.assistantBytes,
                mtpArtifact: preparedModel?.mtpArtifact,
                mtpStatus: status)
        } else {
            let slotLogger = logger
            bundle = try await EngineV2SlotFactory.makeProductionBundle(
                modelId: modelId,
                modelType: modelType,
                isVLM: isVLM,
                modelDirectory: modelDirectory,
                container: container,
                tokenizer: tokenizer,
                sizing: sizing,
                kvBytesCapacity: kvBytesCapacity,
                maxConcurrentRequests: maxConcurrent,
                automaticallySelectConcurrency: !loopConfig.config.backend.engineV2MaxConcurrentIsExplicit
                    && loopConfig.config.backend.engineV2MaxConcurrentByModel[modelId] == nil,
                kvBudget: kvBudget,
                // The serving-set resolved reserve, so the paged capacity
                // decision inside the factory measures headroom against the
                // same reserve every other gate on this load path carves.
                activationReserveBytes: resolvedActivationReserveBytes,
                kvBackendConfig: loopConfig.config.backend.engineV2KVBackend,
                kvBackendConfigByModel: loopConfig.config.backend.engineV2KVBackendByModel,
                kvQuantizationConfig: loopConfig.config.backend.engineV2KVQuantization,
                kvQuantizationConfigByModel: loopConfig.config.backend.engineV2KVQuantizationByModel,
                checkpointQuantizationConfig: loopConfig.config.backend.engineV2KVCheckpointQuantization,
                checkpointQuantizationConfigByModel: loopConfig.config.backend.engineV2KVCheckpointQuantizationByModel,
                mtpAcceptanceConfig: loopConfig.config.backend.mtpAcceptance,
                mtpAcceptanceConfigByModel: loopConfig.config.backend.mtpAcceptanceByModel,
                prefillDeadlineMode:
                    loopConfig.config.backend.prefillDeadlineMode,
                // The loaded artifact's profile identity is independent of
                // SSD reuse eligibility (nil/blank cache hash disables SSD).
                modelArtifactSHA256: modelArtifactSHA256,
                weightHash: cacheEligibleWeightHash,
                specDecPreparation: specDecPreparation,
                preparedModel: preparedModel,
                startServingTelemetry: registerInRuntime,
                logInfo: { slotLogger.info($0) },
                logWarning: { slotLogger.warning($0) })
        }
        let bridge = bundle.bridge

        // A rebuild of a live slot carries that slot's requested grant, so
        // the sub-floor predicate judges the same grant from the first
        // heartbeat and request.
        if let requestedKVBytesCapacity {
            await bridge.carryRequestedKVBytesCapacity(requestedKVBytesCapacity)
        }
        // Register before the slot goes live so capacity heartbeats and
        // cancellation fan-out see the bridge from the first request.
        // (Prefix-cache construction — RAM carve AND the SSD offload tier —
        // budget bookkeeping, stats loggers, and the cache-state log line
        // all live inside the shared slot factory.)
        if registerInRuntime {
            reportPrefixCacheFailure(bridge.prefixCacheModelStatus())
            await engineV2Runtime.register(modelId: modelId, bridge: bridge)
        }
        if isVLM {
            logger.info(
                "engine_v2: serving \(modelId) via ContinuousBatchingV2 "
                    + "(vlm routing: text→v2, media→v2 multimodal prefill "
                    + "(image+video, fail-loud)) "
                    + "[kv=\(bridge.kvBackendKind.rawValue)]")
        } else {
            logger.info(
                "engine_v2: serving \(modelId) via ContinuousBatchingV2 "
                    + "[kv=\(bridge.kvBackendKind.rawValue)]")
        }
        return bundle
    }

    /// A slot whose SSD store did not start serves uncached until it next
    /// loads. Say so where operators look: a fixed public line for
    /// `darkbloom logs`, and the model, cause and fix in `provider.log`.
    /// Called once per published slot, just before its bridge is registered.
    func reportPrefixCacheFailure(_ status: PrefixCacheModelStatus) {
        guard let notice = PrefixCacheDiagnosis.loadNotice(status) else { return }
        logger.warning(.prefixCacheUnavailable)
        FileHandle.standardError.write(Data("WARN: \(notice)\n".utf8))
    }
}
