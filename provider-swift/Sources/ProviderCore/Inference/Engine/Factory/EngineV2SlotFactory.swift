// Copyright © 2026 Eigen Labs.
//
// Shared production v2-slot bridge assembly (v0.7.5 one-engine).
//
// Both slot owners — the coordinator-serving `ProviderLoop` and the
// standalone `darkbloom start --local` server — construct their model
// slots through THIS one path so the assembly can never drift between
// them: snapshot the loaded module's EOS config out of the container,
// apply the model-specific EOS policy (`ModelEOSPolicy`), build the
// production CBv2 engine over the loaded module (using the Gemma 4 VLM's
// directly owned text tower), and wrap it in an `EngineV2Bridge` via the
// fail-loud `EngineV2Factory.makeBridge` (any construction failure emits the
// ERROR `engine_v2_refusal` telemetry and throws — the caller unloads and
// maps to a 503; there is no legacy fallback).
//
// Call-site differences stay at the call sites: the ProviderLoop
// registers the bridge with `EngineV2Runtime` (heartbeat/cancel fan-out)
// and supports its own `EngineV2SlotHooks` test seam; the standalone
// server keeps its slots private to the HTTP endpoint. Test seams here
// are limited to `makeEngineOverride` (scripted engines, no weights).

import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import ProviderCoreFoundation

enum EngineV2SlotFactory {

    static func shouldLogPrefillDeadlineProjectionBypass(
        configuredMode: PrefillDeadlineMode?,
        environment: [String: String]
    ) -> Bool {
        PrefillDeadlineMode.resolve(
            configured: configuredMode,
            environment: environment) == .enforce
            && !EngineV2Factory.prefillDeadlineProjectionSupported(
                environment: environment)
    }

    /// Narrow assembly seams for production-order regression tests. Normal
    /// callers use the empty value and execute only concrete production code.
    struct AssemblyOverrides {
        var gemmaMTPVerification: EngineV2BenchmarkMTPVerification? = nil
        var checkpointPartition: EngineV2BenchmarkCheckpointPartition = .production
        var promptContractID: String? = nil
        var deadlineProfiles: [DeadlinePerformanceProfile]? = nil
        var deadlineHardware: HardwareInfo? = nil
        var completeCheckpointIdentity: CBv2CompleteCheckpointIdentity? = nil
        var pagedPreflight: (([CBv2LayerKind]) throws -> Void)? = nil
        var makePrefixCache:
            (([CBv2LayerKind], CBv2PrefixReuseCapability) async -> SSDPrefixCache?)? = nil
    }

    /// Human-readable cache state for the slot-serving log line.
    static func prefixCacheStateDescription(
        residentEnabled: Bool = false,
        hybridEnabled: Bool = false,
        ssdCache: SSDPrefixCache?,
        completeCheckpointEnabled: Bool = false
    ) -> String {
        let resident = hybridEnabled ? "memory=on (exact recurrent checkpoints)"
            : residentEnabled ? "memory=on (zero-copy paged L1)" : "memory=off"
        if completeCheckpointEnabled {
            return "on (\(resident), ssd=on: encrypted complete checkpoints, matched-request staging)"
        }
        if let ssdCache {
            // Saturating sum: an operator-set
            // DARKBLOOM_PREFIX_CACHE_SSD_MIN_EFFECTIVE_TOKENS near Int.max
            // must not trap while FORMATTING this load-time log line (the
            // actual staging/donation gates already saturate — mirror them).
            let (floor, floorOverflow) = ssdCache.config.adoptionBoundTokens
                .addingReportingOverflow(ssdCache.config.minEffectiveTokens)
            let floorDesc = floorOverflow ? "Int.max (saturated)" : "\(floor)"
            return "on (\(resident), ssd=on: encrypted offload, HMAC-keyed names, "
                + "15-min sliding TTL, NO memory carve, per-donation gate "
                + "> \(floorDesc) tok — T-041)"
        }
        return residentEnabled || hybridEnabled ? "on (\(resident), ssd=off)" : "off"
    }

    /// Build the production `EngineV2Bridge` for a freshly-loaded model.
    /// THROWS on any construction failure (the factory emits the ERROR
    /// `engine_v2_refusal` event first) — the caller unloads + maps to 503.
    ///
    /// - Parameters:
    ///   - modelId: catalog id the slot serves under.
    ///   - modelType: `model_type` from config.json (EOS policy input).
    ///   - isVLM: config declares `vision_config` — Gemma serves its owned
    ///     text tower, while Qwen3-VL serves the loaded wrapper directly.
    ///   - modelDirectory: checkpoint dir (prompt-contract identity input).
    ///   - tokenizer: the container's tokenizer handle.
    ///   - sizing: scheduler-free sizing snapshot (fp16 KV rate, context,
    ///     default max tokens).
    ///   - kvBytesCapacity: this slot's total live-KV grant, already
    ///     re-sliced against co-resident slots by the caller. SSD caching
    ///     does not carve this grant.
    ///   - maxConcurrentRequests: effective `engine_v2_max_concurrent`.
    ///   - kvBudget: process-wide shared KV reservation ledger (nil ⇒ no
    ///     shared gating — unit tests only; both production callers pass
    ///     their ledger).
    ///   - modelArtifactSHA256: verified identity of the loaded artifact for
    ///     serving-profile matching, independent of prefix-cache policy.
    ///   - weightHash: the slot's verified weight hash binding for SSD
    ///     artifacts. Nil or blank disables reusable SSD caching.
    ///   - environment: runtime policy environment (including prefix-cache,
    ///     MTP, KV-backend, and prefill-deadline controls); injectable for
    ///     tests.
    ///   - emitTelemetry: injectable sink (tests); nil ⇒ shared client.
    ///   - makeEngineOverride: scripted engine builder for tests
    ///     ((modelId, engine capacity) — mirrors
    ///     `ProviderLoop.EngineV2SlotHooks`); nil ⇒ the real
    ///     `EngineV2Factory.makeProductionEngine`. SSD cache instances and
    ///     stats logging exist only on the production path.
    ///   - logInfo: sink for shared-tower + cache-state info lines.
    ///   - logWarning: sink for the both-tiers-requested WARN line.
    static func makeProductionBridge(
        modelId: String,
        modelType: String?,
        isVLM: Bool,
        modelDirectory: URL?,
        container: ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        kvBytesCapacity: Int,
        glm5NextRowsReferenceBytes: Int? = nil,
        maxConcurrentRequests: Int,
        kvBudget: GlobalKVCacheBudget?,
        kvBackendConfig: String = "auto",
        kvBackendConfigByModel: [String: String] = [:],
        kvQuantizationConfig: String = "native",
        kvQuantizationConfigByModel: [String: String] = [:],
        checkpointQuantizationConfig: String = "balanced",
        checkpointQuantizationConfigByModel: [String: String] = [:],
        mtpAcceptanceConfig: String? = nil,
        mtpAcceptanceConfigByModel: [String: String] = [:],
        prefillDeadlineMode: PrefillDeadlineMode? = nil,
        modelArtifactSHA256: String? = nil,
        weightHash: String? = nil,
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment(),
        emitTelemetry: (@Sendable (TelemetryEvent) -> Void)? = nil,
        makeEngineOverride: (@Sendable (String, Int) throws -> any CBv2Engine)? = nil,
        logInfo: @escaping @Sendable (String) -> Void = { _ in },
        logWarning: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> EngineV2Bridge {
        try await makeProductionBundle(
            modelId: modelId,
            modelType: modelType,
            isVLM: isVLM,
            modelDirectory: modelDirectory,
            container: container,
            tokenizer: tokenizer,
            sizing: sizing,
            kvBytesCapacity: kvBytesCapacity,
            glm5NextRowsReferenceBytes: glm5NextRowsReferenceBytes,
            maxConcurrentRequests: maxConcurrentRequests,
            kvBudget: kvBudget,
            kvBackendConfig: kvBackendConfig,
            kvBackendConfigByModel: kvBackendConfigByModel,
            kvQuantizationConfig: kvQuantizationConfig,
            kvQuantizationConfigByModel: kvQuantizationConfigByModel,
            checkpointQuantizationConfig: checkpointQuantizationConfig,
            checkpointQuantizationConfigByModel: checkpointQuantizationConfigByModel,
            mtpAcceptanceConfig: mtpAcceptanceConfig,
            mtpAcceptanceConfigByModel: mtpAcceptanceConfigByModel,
            prefillDeadlineMode: prefillDeadlineMode,
            modelArtifactSHA256: modelArtifactSHA256,
            weightHash: weightHash,
            specDecPreparation: SpecDecPreparation(
                artifact: nil,
                status: .disabled(.configDisabled, configured: false)),
            environment: environment,
            emitTelemetry: emitTelemetry,
            makeEngineOverride: makeEngineOverride,
            logInfo: logInfo,
            logWarning: logWarning
        ).bridge
    }

    /// Production bundle assembly. Assistant preparation is deliberately
    /// fail-open; direct target resolution and engine construction fail loud.
    static func makeProductionBundle(
        modelId: String,
        modelType: String?,
        isVLM: Bool,
        modelDirectory: URL?,
        container: ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        kvBytesCapacity: Int,
        glm5NextRowsReferenceBytes: Int? = nil,
        maxConcurrentRequests: Int,
        automaticallySelectConcurrency: Bool = false,
        constructionPurpose: EngineV2Factory.ConstructionPurpose = .serving,
        kvBudget: GlobalKVCacheBudget?,
        activationReserveBytes: UInt64? = nil,
        kvBackendConfig: String = "auto",
        kvBackendConfigByModel: [String: String] = [:],
        kvQuantizationConfig: String = "native",
        kvQuantizationConfigByModel: [String: String] = [:],
        checkpointQuantizationConfig: String = "balanced",
        checkpointQuantizationConfigByModel: [String: String] = [:],
        mtpAcceptanceConfig: String? = nil,
        mtpAcceptanceConfigByModel: [String: String] = [:],
        prefillDeadlineMode: PrefillDeadlineMode? = nil,
        modelArtifactSHA256: String? = nil,
        weightHash: String? = nil,
        specDecPreparation: SpecDecPreparation,
        preparedModel: EngineV2PreparedModel? = nil,
        assemblyOverrides: AssemblyOverrides = AssemblyOverrides(),
        environment: [String: String] = SSDPrefixCacheFactory.sanitizedProcessEnvironment(),
        persistentTestNamespace: SSDPersistentTestKeyNamespace? = nil,
        deadlineQualificationCacheIsolation: DeadlineQualificationCacheIsolation? = nil,
        startServingTelemetry: Bool = true,
        emitTelemetry: (@Sendable (TelemetryEvent) -> Void)? = nil,
        makeEngineOverride: (@Sendable (String, Int) throws -> any CBv2Engine)? = nil,
        assistantLoader: any ProviderMTPAssistantLoading = ProductionProviderMTPAssistantLoader(),
        logInfo: @escaping @Sendable (String) -> Void = { _ in },
        logWarning: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> ProviderEngineBundle {
        var environment = SDKFeatureDefaults.slotEnvironment(environment, modelID: modelId, modelType: modelType)
        let kvPrecision = try EngineV2KVQuantizationPolicy.resolve(
            modelType: modelType, global: kvQuantizationConfig,
            byModel: kvQuantizationConfigByModel, modelID: modelId, environment: environment)
        let checkpointPrecision = try PrefixCachePolicy.checkpointPrecision(
            modelId: modelId, modelType: modelType, global: checkpointQuantizationConfig,
            byModel: checkpointQuantizationConfigByModel, environment: environment)
        environment[EngineV2KVQuantizationPolicy.environmentKey] = kvPrecision.rawValue
        logInfo("engine_v2: \(modelId) live KV precision \(kvPrecision.rawValue)")
        // Check explicit fixture ownership before any cache or model preparation.
        try deadlineQualificationCacheIsolation?.validate(environment: environment)
        let deviceActivity = kvBudget?.serviceBudget.beginUnboundedActivity()
        defer { deviceActivity?.finish() }
        try persistentTestNamespace?.validate(environment: environment)
        // Per-model selection wins. Apply multimodal vetoes before allocation;
        // prepareProductionBackend then resolves auto, the fleet kill switch,
        // and degrade-or-refuse policy. Cache construction uses that final kind.
        let parsedKVBackend = EngineV2KVBackendPolicy.parseSelection(
            global: kvBackendConfig, byModel: kvBackendConfigByModel, modelID: modelId)
        if let unrecognized = parsedKVBackend.unrecognized {
            logWarning(
                "engine_v2: unrecognized engine_v2_kv_backend value "
                    + "\"\(unrecognized)\" for \(modelId) — using \"auto\"")
        }
        let vetoed = EngineV2KVBackendPolicy.applySlotVetoes(
            selection: parsedKVBackend.selection,
            isVLM: isVLM,
            pagedHonorsSpanMasks: PagedLayerCache.honorsSpanMaskContextsByConstruction)
        let kvBackendSelection = vetoed.selection
        if let veto = vetoed.veto {
            logInfo(
                "engine_v2: \(modelId) paged KV backend forced to contiguous "
                    + "(\(veto))")
        }
        let prepared: EngineV2PreparedModel
        if let preparedModel {
            prepared = preparedModel
        } else {
            // Scripted engines retain the configured status but never load an assistant.
            let preparation = makeEngineOverride == nil ? specDecPreparation
                : SpecDecPreparation(artifact: nil, status: specDecPreparation.status)
            prepared = try await prepareProductionModel(
                modelId: modelId,
                isVLM: isVLM,
                modelDirectory: modelDirectory,
                container: container,
                specDecPreparation: preparation,
                maximumContextLength: sizing.maxContextLength,
                assistantLoader: assistantLoader,
                emitTelemetry: emitTelemetry,
                logInfo: logInfo,
                logWarning: logWarning)
        }
        let snapshot = prepared.snapshot
        let servingModel = prepared.servingModel
        // Prompt and sampled ids index the model's token tables directly: the
        // tokenizer and the logits must fit them before anything is served. A
        // scripted engine runs no weights, so it has no tables to fit.
        let tokenTableRowCount: Int? = try makeEngineOverride != nil ? nil
            : EngineV2TokenIDBounds.validateLoadedModel(servingModel, tokenizer: tokenizer.inner)
        // Flint's decoded configuration validates the artifact context bound.
        // Keep backend sizing and pre-submit admission on that same authority,
        // even when the generic sizing snapshot is absent or stale.
        let flintContextTokens = (servingModel as? FlintModel)?.configuration.maxPositionEmbeddings
        let maxContextLength = flintContextTokens ?? sizing.maxContextLength
        let assistantHandle = prepared.assistant
        (assistantHandle?.drafter as? Gemma4CBv2MTPDrafter)?.groupRounds =
            MTPAutomaticVerificationPolicy.gemmaGroupRounds(modelID: modelId)
        let mtpStatus = prepared.mtpStatus
        let automaticRectangularTokens = MTPAutomaticVerificationPolicy.maxRectangularTokens(
            environment: environment, modelID: modelId)
        let mtpVerification = providerMTPVerificationPolicy(
            for: assistantHandle?.drafter,
            automaticRectangularTokens: automaticRectangularTokens)
        if MuseGlimmerModelPolicy.matchesModelID(modelId),
            let unrecognized = MTPAutomaticVerificationPolicy.museGlimmerDraftDepth(
                environment: environment).unrecognized {
            logWarning(
                "engine_v2: unrecognized \(MTPAutomaticVerificationPolicy.museGlimmerDraftDepthEnvironmentKey) "
                    + "value \"\(unrecognized)\" for \(modelId) — using \"fixed\"")
        }
        let mtpAcceptance = MTPAcceptancePolicy.resolve(
            global: mtpAcceptanceConfig, byModel: mtpAcceptanceConfigByModel, modelID: modelId)
        if let unrecognized = mtpAcceptance.unrecognized {
            logWarning(
                "engine_v2: unrecognized mtp_acceptance value "
                    + "\"\(unrecognized)\" for \(modelId) — using \"exact\"")
        }
        if assistantHandle != nil, case .typical(let delta) = mtpAcceptance.acceptance {
            logInfo(
                "engine_v2: \(modelId) MTP acceptance typical delta=\(delta) "
                    + "(sampled output is not distribution-exact; greedy rows unchanged)")
        }
        var mtpConfig = Self.productionMTPConfig(
            hasAssistant: assistantHandle != nil,
            usesRequestStatefulDrafter: assistantHandle?.drafter is any CBv2MTPRequestStatefulDrafter,
            modelID: modelId,
            hasBenchmarkVerificationOverride: assemblyOverrides.gemmaMTPVerification != nil,
            liveKVPrecision: kvPrecision,
            verification: mtpVerification,
            acceptance: mtpAcceptance.acceptance, environment: environment)
        // Exact Muse Glimmer rounds hold up to four decoding requests by default (`wide`);
        // `DARKBLOOM_MTP_MUSE_GLIMMER_ROWS=2` (paired) or `1` (single) override it.
        if let unrecognized = MTPAutomaticVerificationPolicy.applyMuseGlimmerSpeculativeRows(
            to: &mtpConfig, modelID: modelId, environment: environment) {
            logWarning(
                "engine_v2: unrecognized \(MTPAutomaticVerificationPolicy.museGlimmerSpeculativeRowsEnvironmentKey) "
                    + "value \"\(unrecognized)\" for \(modelId) — using \"wide\"")
        }
        if assistantHandle != nil, let limit = mtpConfig.maxDraftPromptTokens {
            logInfo("engine_v2: \(modelId) MTP drafts only for prompts of at most \(limit) tokens")
        }
        let layerSubmission = InklingLayerSubmission.decide(modelID: modelId, environment: environment)
        GemmaLayerSubmission.logger.info("\(GemmaLayerSubmission.startupLine(modelID: modelId, layerSubmission))")
        if assistantHandle?.drafter is Inkling2DSparkDrafter {
            // The drafter's own engine profile: up to 7 drafts, up to 8
            // speculating rows, adaptive depth down to plain decode. The
            // operator's acceptance setting still applies,
            // DARKBLOOM_INKLING_MTP_MAX_DRAFT may lower the cap,
            // DARKBLOOM_INKLING_MTP_FIXED_DRAFT fixes the depth and
            // DARKBLOOM_INKLING_MTP_COUPLED sets coupled drafting.
            let maxDraft = Inkling2MTPProfilePolicy.maxDraftTokens(environment: environment)
            if let unrecognized = maxDraft.unrecognized {
                logWarning(
                    "engine_v2: unrecognized \(Inkling2MTPProfilePolicy.maxDraftKey) value "
                        + "\"\(unrecognized)\" for \(modelId) — using \(maxDraft.tokens)")
            } else if maxDraft.tokens != Inkling2MTPProfilePolicy.defaultMaxDraftTokens {
                logInfo("engine_v2: \(modelId) MTP max draft tokens \(maxDraft.tokens)")
            }
            let fixedDraft = Inkling2MTPProfilePolicy.fixedDraftTokens(cap: maxDraft, environment: environment)
            if let unrecognized = fixedDraft.unrecognized {
                logWarning(
                    "engine_v2: unrecognized \(Inkling2MTPProfilePolicy.fixedDraftKey) value "
                        + "\"\(unrecognized)\" for \(modelId) — drafting stays adaptive")
            } else if let tokens = fixedDraft.tokens {
                logInfo("engine_v2: \(modelId) MTP fixed draft tokens \(tokens)")
            }
            let coupled = Inkling2MTPProfilePolicy.coupledProposals(
                modelID: modelId, environment: environment)
            if coupled {
                logInfo("engine_v2: \(modelId) MTP coupled drafting on")
            }
            mtpConfig = Inkling2MTPProfilePolicy.engineConfig(
                maxDraft: maxDraft, fixedDraft: fixedDraft.tokens, coupled: coupled)
            mtpConfig.acceptance = mtpAcceptance.acceptance
        }
        // DARKBLOOM_GEMMA4_MTP_COUPLED sets Gemma 4's coupled drafting (off by default).
        if Gemma4MTPCoupledPolicy.coupledProposals(
            drafter: assistantHandle?.drafter, environment: environment)
        {
            mtpConfig.coupledProposals = true
            logInfo("engine_v2: \(modelId) MTP coupled drafting on")
        }
        // Per-build SDK switches this release turns on where they were measured;
        // the operator's value (read above by the SDK) wins.
        let sdkDefaults = SDKFeatureDefaults.applyMTPDefaults(
            to: &mtpConfig, modelId: modelId, environment: environment, modelType: modelType)
        if !sdkDefaults.isEmpty, mtpConfig.enabled {
            let line = SDKFeatureDefaults.slotLine(modelId: modelId, modelType: modelType, on: sdkDefaults)
            logInfo(line)
            SDKFeatureDefaults.logSlotLine(line)
        }
        if let line = SDKFeatureDefaults.applySharedProfile(
            to: &mtpConfig, modelID: modelId, modelType: modelType, environment: environment) {
            logInfo(line)
            SDKFeatureDefaults.logSlotLine(line)
        }
        if mtpConfig.logprobSpeculation, mtpConfig.enabled {
            // As the round driver runs it: the drafter's required mode replaces
            // the declared one, and the SDK takes the opt-in only on an exact
            // verify path (`CBv2MTPConfig.effectiveLogprobSpeculation`).
            logInfo(
                "engine_v2: \(modelId) MTP logprob rows: "
                    + SDKFeatureDefaults.logprobRowsSummary(
                        mtpConfig, drafterMode: assistantHandle?.drafter?.requiredVerificationMode))
        }
        if let verification = assemblyOverrides.gemmaMTPVerification {
            mtpConfig = try verification.applying(
                to: mtpConfig, target: servingModel, drafter: assistantHandle?.drafter)
        }
        let mtpPerformanceConfiguration = ServingMTPConfiguration.resolve(
            config: mtpConfig, artifact: prepared.mtpArtifact)
        // Same model-specific EOS augmentation as always (GPT-OSS/Harmony
        // adds its generation-config action stops) — from the
        // scheduler-free policy home.
        let eosTokenIds = ModelEOSPolicy.effectiveEOSTokenIds(
            modelId: modelId,
            modelType: modelType,
            base: snapshot.eosTokenIds,
            tokenToId: { tokenizer.inner.convertTokenToId($0) }
        )
        // Artifact sampling defaults (`generation_config.json`) for admitted
        // families; `.legacy` (greedy) for everything else. Resolved once
        // here, alongside the stop-token set, never per request.
        let samplingDefaults = EngineV2SamplingDefaults.resolve(
            modelId: modelId,
            modelType: modelType,
            modelDirectory: modelDirectory,
            environment: environment)

        // SSD offload never carves the live KV grant.
        let engineKVBytesCapacity = kvBytesCapacity
        let promptContractID =
            assemblyOverrides.promptContractID
            ?? modelDirectory.flatMap {
                try? PromptContractIdentity.compute(modelDirectory: $0)
            }
        // Resident L1 must be configured before the paged backend is built;
        // unlike SSD L2 it owns no snapshot object that can be injected after
        // resolution. The backend consumes this only when it actually resolves
        // paged, and disables it for model capabilities that cannot restore
        // attention-only state. GLM's protected engine hosts neither resident
        // tier, so the operator's resident opt-in never reaches it: GLM keeps
        // its SSD checkpoints instead of refusing the load.
        let hostsResidentTiers = EngineV2Factory.glm5NextTarget(model: servingModel) == nil
        if !hostsResidentTiers, PrefixCachePolicy.isMemoryEnabled(environment: environment) {
            logWarning(
                "engine_v2: \(modelId) has no resident prefix tier; ignoring "
                    + "\(PrefixCachePolicy.memoryEnvironmentFlag) and keeping its SSD checkpoints")
        }
        let blocksAttentionReuse = EngineV2Factory.drafterBlocksAttentionPrefixReuse(
            drafter: assistantHandle?.drafter, mtpConfig: mtpConfig, environment: environment)
        let residentPrefixCache = hostsResidentTiers && !blocksAttentionReuse ? PrefixCachePolicy.residentConfig(
            modelId: modelId,
            promptContractID: promptContractID,
            environment: environment) : nil
        let hybridPrefixCache = hostsResidentTiers ? PrefixCachePolicy.hybridConfig(
            modelId: modelId, promptContractID: promptContractID,
            kvBytesCapacity: engineKVBytesCapacity,
            hasMTPDrafter: assistantHandle?.drafter != nil,
            supportsMTPPrefixCheckpoint: assistantHandle?.drafter is any CBv2MTPPrefixCheckpointDrafter,
            environment: environment) : nil
        // Paged storage hosts the bank only for an artifact qualified on it,
        // at that artifact's budget. Contiguous storage keeps the config above.
        let pagedHybridPrefixCache = hostsResidentTiers ? PagedRecurrentBankPolicy.config(
            modelId: modelId, modelType: modelType, promptContractID: promptContractID,
            kvBytesCapacity: engineKVBytesCapacity,
            hasMTPDrafter: assistantHandle?.drafter != nil,
            supportsMTPPrefixCheckpoint: assistantHandle?.drafter is any CBv2MTPPrefixCheckpointDrafter,
            environment: environment) : nil
        let preparedBackend: EngineV2Factory.ProductionBackendPreparation?
        if makeEngineOverride == nil {
            do {
                preparedBackend = try EngineV2Factory.prepareProductionBackend(
                    model: servingModel,
                    modelID: modelId,
                    modelArtifactSHA256: modelArtifactSHA256,
                    constructionPurpose: constructionPurpose,
                    automaticallySelectConcurrency: automaticallySelectConcurrency,
                    // Keep exact static qualification across transient power/
                    // thermal changes. The bridge gates admission dynamically.
                    performanceQualificationAllowed: !mtpConfig.effectiveEnabled
                        || mtpPerformanceConfiguration != nil,
                    mtpPerformanceConfiguration: mtpPerformanceConfiguration,
                    kvBudget: kvBudget,
                    kvBytesCapacity: engineKVBytesCapacity,
                    glm5NextRowsReferenceBytes: glm5NextRowsReferenceBytes,
                    maxConcurrentRequests: maxConcurrentRequests,
                    kvBackend: kvBackendSelection,
                    maxContextLength: maxContextLength > 0 ? maxContextLength : nil,
                    environment: environment,
                    residentPrefixCache: residentPrefixCache,
                    hybridPrefixCache: hybridPrefixCache,
                    pagedHybridPrefixCache: pagedHybridPrefixCache,
                    nativeKVLayerIndices: EngineV2KVQuantizationPolicy.nativeAssistantAccessLayers(
                        layerKinds: (servingModel as? Gemma4TextModel)?.cbv2LayerKinds ?? [],
                        gemmaAssistantActive: EngineV2KVQuantizationPolicy.gemmaAssistantAccessExpected(
                            assistantAttached: assistantHandle?.drafter != nil,
                            mtpEnabled: mtpConfig.effectiveEnabled, status: mtpStatus)),
                    pagedPreflightOverride: assemblyOverrides.pagedPreflight)
            } catch {
                EngineV2Factory.emitRefusalTelemetry(
                    modelId: modelId,
                    reason: EngineV2RefusalReason.classify(error),
                    error: error,
                    emitTelemetry: emitTelemetry)
                throw error
            }
        } else {
            preparedBackend = nil
            try EngineV2Factory.configureNativeQwen4Batching(model: servingModel, environment: environment)
        }
        // Preparation resolved the cap once for backend sizing and the engine.
        // Its value must also drive bridge accounting and reported capacity.
        // Scripted engines have no preparation, so apply the same pure policy.
        let effectiveMaxConcurrentRequests = preparedBackend?.effectiveMaxConcurrentRequests
            ?? EngineV2Factory.nativeConcurrentRequestLimit(
                requested: constructionPurpose == .benchmark ? max(1, maxConcurrentRequests)
                    : ServingPerformanceProfiles.concurrency(
                        configured: UInt64(max(1, maxConcurrentRequests))),
                model: servingModel, environment: environment)
        // Before anything reads the drafter's price: with
        // `DARKBLOOM_INKLING2_DSPARK_BOUNDED_ROWS` it follows from what this
        // slot's engine runs in one step.
        if let drafter = assistantHandle?.drafter as? Inkling2DSparkDrafter,
            let scheduler = preparedBackend?.schedulerConfig
        {
            drafter.stateLimits = .init(
                promptRows: max(
                    scheduler.prefillChunkSize, scheduler.soloPrefillStripeTokens ?? 0,
                    scheduler.maxBatchedTokensPerStep),
                requests: effectiveMaxConcurrentRequests)
        }

        // SSD staging reserves transient RAM through GlobalKVCacheBudget;
        // refused staging falls back to recomputation. Complete recurrent
        // checkpoints and attention-only blocks have separate codecs/gates.
        // Resident payloads were prepared above only with the memory opt-in.
        // VLM slots use the resolved serving text tower's layer kinds.
        let completePreparation = await prepareCompletePrefixCache(
            modelId: modelId, model: servingModel, preparedBackend: preparedBackend,
            checkpointQuantization: checkpointPrecision.configuration,
            weightHash: weightHash, promptContractID: promptContractID,
            mtpDrafter: assistantHandle?.drafter, mtpConfig: mtpConfig,
            kvBudget: kvBudget, environment: environment,
            persistentTestNamespace: persistentTestNamespace,
            identityOverride: assemblyOverrides.completeCheckpointIdentity)
        let ssdHybridCheckpointStore = completePreparation?.cache
        let attentionPreparation: AttentionPrefixCachePreparation
        if let completePreparation {
            // A complete-checkpoint target must never fall through to incomplete
            // attention-only storage, including when construction is disabled.
            attentionPreparation = .init(status: completePreparation.status)
        } else if blocksAttentionReuse {
            attentionPreparation = .init(status: .init(state: .disabled, reason: .unsupportedLayout))
        } else {
            attentionPreparation = await prepareAttentionPrefixCache(
                modelId: modelId, preparedBackend: preparedBackend,
                scriptedEngine: makeEngineOverride != nil,
                weightHash: weightHash, promptContractID: promptContractID,
                kvBudget: kvBudget, environment: environment,
                persistentTestNamespace: persistentTestNamespace,
                makePrefixCache: assemblyOverrides.makePrefixCache,
                emitTelemetry: emitTelemetry, logInfo: logInfo, logWarning: logWarning)
        }
        let ssdPrefixCache = attentionPreparation.cache
        let prefixCacheStatus = PrefixCacheModelStatus(
            modelId: modelId,
            backend: preparedBackend.map { PrefixCacheStatusBackend($0.kind) } ?? .unknown,
            replayStrategy: ssdHybridCheckpointStore == nil
                ? PrefixCacheReplayStrategy(attentionPreparation.capability) : .direct,
            state: attentionPreparation.status.state,
            reason: attentionPreparation.status.reason,
            detail: attentionPreparation.status.failure)
        let enginePrefixCache: (any CBv2PrefixCache)? = ssdPrefixCache

        let makeEngine: () throws -> EngineV2Factory.ProductionBuild
        if let makeEngineOverride {
            // Scripted engines are backend-less stubs: report contiguous
            // (the shared-gate/reslice default) with no fallback.
            makeEngine = {
                EngineV2Factory.ProductionBuild(
                    engine: try makeEngineOverride(modelId, engineKVBytesCapacity),
                    fixedRequestBytes: 0,
                    kvBackendKind: .contiguous,
                    kvBackendFallbackReason: nil,
                    effectiveMaxConcurrentRequests: effectiveMaxConcurrentRequests)
            }
        } else {
            guard let preparedBackend else {
                preconditionFailure("production backend preparation missing")
            }
            var templateProbe = preparedBackend.schedulerConfig
            templateProbe.canonicalBoundaryRule = nil
            let templateBoundaryRule = TemplateBoundaryRule.rule(
                for: templateProbe, tokenizer: tokenizer.inner,
                modelType: modelType, modelID: modelId, logInfo: logInfo)
            makeEngine = {
                try EngineV2Factory.assembleProductionBuild(
                    model: servingModel,
                    tokenizer: tokenizer.inner,
                    prefixCache: enginePrefixCache,
                    completePrefixCache: ssdHybridCheckpointStore,
                    checkpointQuantization: completePreparation?.checkpointQuantization,
                    maxConcurrentRequests: maxConcurrentRequests,
                    mtpDrafter: assistantHandle?.drafter,
                    mtpConfig: mtpConfig,
                    preparedBackend: preparedBackend,
                    kvBudget: kvBudget,
                    constructionPurpose: constructionPurpose,
                    checkpointPartition: assemblyOverrides.checkpointPartition,
                    templateBoundaryRule: templateBoundaryRule,
                    layerSubmissionStride: layerSubmission.stride,
                    neighborRules: EngineNeighborRules.rules(modelID: modelId, environment: environment),
                    mixedCarryRounds: MTPAutomaticVerificationPolicy.mixedCarryRounds(modelID: modelId),
                    environment: environment)
            }
        }

        var targetKVBytesPerToken: Int
        if let preparedBackend {
            targetKVBytesPerToken = slotKVBytesPerToken(
                resolvedKind: preparedBackend.kind,
                pagedPoolDType: preparedBackend.pagedPoolDType,
                nativeLayerDTypes: preparedBackend.nativeLayerDTypes,
                pagedPoolConfig: preparedBackend.pagedPoolConfig,
                layerKinds: preparedBackend.layerKinds,
                nominalFP16BytesPerToken: sizing.fp16KVBytesPerToken,
                servingModelIsGPTOSS: servingModel is GPTOSSModel)
        } else {
            targetKVBytesPerToken = sizing.fp16KVBytesPerToken
        }
        // GLM step scratch grows with each row's context, so it is reported and
        // reserved per token beside KV; its setup envelope is not per token.
        let glm5NextTarget = EngineV2Factory.glm5NextTarget(model: servingModel)
        var glm5NextStepSetupBytes = 0
        if glm5NextTarget != nil, let preparedBackend {
            guard let scratch = try preparedBackend.glm5NextStepScratch(),
                let rate = GLM5NextCoordinatorServing.requestBytesPerToken(
                    kvBytesPerToken: targetKVBytesPerToken,
                    stepScratchBytesPerToken: scratch.bytesPerContextToken)
            else {
                throw EngineV2ProductionError.pagedUnavailable("GLM step-scratch price unavailable")
            }
            targetKVBytesPerToken = rate
            glm5NextStepSetupBytes = scratch.setupBytes
        }
        let assistantStateBytesPerToken = assistantHandle?.drafter?.requestStateBytesPerToken ?? 0
        let assistantStateTokenGranularity =
            assistantHandle?.drafter?.requestStateTokenGranularity ?? 1
        let assistantStateTokenAllocationPadding =
            assistantHandle?.drafter?.requestStateTokenAllocationPadding ?? 0
        let (processKVBytesPerToken, processRateOverflow) = targetKVBytesPerToken
            .addingReportingOverflow(assistantStateBytesPerToken)
        guard !processRateOverflow else {
            throw EngineV2ProductionError.noKVHeadroom
        }

        let resolvedPartialPrefillCap =
            EngineV2Factory.maxConcurrentPartialPrefills(
                environment: environment)
        if shouldLogPrefillDeadlineProjectionBypass(
            configuredMode: prefillDeadlineMode,
            environment: environment)
        {
            logInfo(
                "engine_v2_prefill_deadline model_id=\(modelId) "
                    + "effective=ordinary_submit "
                    + "reason=partial_prefill_projection_unsupported "
                    + "max_concurrent_partial_prefills="
                    + (resolvedPartialPrefillCap.map(String.init) ?? "unlimited"))
        }

        // Capture the final scheduler after serving/backend policy; deadline
        // evidence can never feed back into these construction decisions.
        let deadlineRuntime = preparedBackend.map { backend in
            DeadlineRuntimeConfiguration(
                configuredContextTokens: maxContextLength,
                effectiveMaxConcurrency: backend.schedulerConfig.maxConcurrentRequests,
                prefillChunkSize: backend.schedulerConfig.prefillChunkSize,
                maxConcurrentPartialPrefills: backend.schedulerConfig.maxConcurrentPartialPrefills ?? 0,
                mixedPrefillTokenCap: backend.schedulerConfig.mixedStepPrefillTokenCap,
                soloPrefillStripeTokens: backend.schedulerConfig.soloPrefillStripeTokens)
        }
        let deadlineProfiles = assemblyOverrides.deadlineProfiles ?? DeadlinePerformanceProfiles.reviewed
        let deadlineProfile = deadlineRuntime.flatMap { runtime in
            constructionPurpose == .serving && preparedBackend?.kvQuantization == .native
                && (!mtpConfig.effectiveEnabled || mtpPerformanceConfiguration != nil)
                ? DeadlinePerformanceProfiles.resolve(modelID: modelId,
                    artifactSHA256: modelArtifactSHA256 ?? weightHash,
                    kvBackend: preparedBackend!.kind.rawValue, runtime: runtime,
                    hardware: deadlineProfiles.isEmpty ? nil
                        : (assemblyOverrides.deadlineHardware ?? DeadlinePerformanceProfiles.detectedHardware),
                    environment: environment, mtp: mtpPerformanceConfiguration,
                    cacheIsolation: deadlineQualificationCacheIsolation, profiles: deadlineProfiles)
                : nil
        }

        let residentEvidence = weightHash.flatMap { modelHash in
            promptContractID.flatMap { contract in
                ResidentPrefixCacheEvidence(
                    modelId: modelId, modelAggregateHash: modelHash, promptContractID: contract)
            }
        }
        let bridge = try EngineV2Factory.makeBridge(
            modelId: modelId,
            tokenizer: tokenizer,
            eosTokenIds: eosTokenIds,
            extraEOSTokens: snapshot.extraEOSTokens,
            stopStringScope: ModelEOSPolicy.stopStringScope(modelId: modelId, modelType: modelType),
            samplingDefaults: samplingDefaults,
            defaultMaxTokens: sizing.defaultMaxTokens,
            // The model window: a request without max_tokens is cut to what its
            // prompt leaves of it, and a slot that advertises no context holds
            // every request to it (`EngineV2Bridge.modelWindowTokens`).
            defaultMaxTokensContextLimit: maxContextLength > 0 ? maxContextLength : nil,
            maxConcurrentRequests: effectiveMaxConcurrentRequests,
            performanceProfile: preparedBackend?.performanceProfile,
            deadlineProfile: deadlineProfile,
            deadlineRuntimeConfiguration: deadlineRuntime,
            promptWorkIdentity: (modelArtifactSHA256 ?? weightHash).flatMap { hash in
                promptContractID.map { PromptWorkIdentity(modelArtifactHash: hash, promptContractID: $0) }
            },
            // Only a serving slot keeps its rate-floor reference in the provider's folder.
            deadlineRateFloorPersistent: constructionPurpose == .serving,
            unqualifiedMaxConcurrentRequests: ServingPerformanceProfiles.concurrency(
                configured: UInt64(max(1, maxConcurrentRequests))),
            prefillDeadlineMode: prefillDeadlineMode,
            advertisedContextTokens: glm5NextTarget != nil ? sizing.maxContextLength
                : flintContextTokens ?? Qwen4SupportPolicy.contextLimit(
                modelID: modelId, modelType: modelType,
                nativeContextTokens: sizing.maxContextLength, environment: environment)
                ?? Bonsai9BModelPolicy.contextLimit(modelId: modelId, modelType: modelType,
                    nativeContextTokens: sizing.maxContextLength)
                ?? MuseGlimmerModelPolicy.contextLimit(modelId: modelId, modelType: modelType,
                    nativeContextTokens: sizing.maxContextLength)
                ?? (preparedBackend?.performanceProfile == nil && deadlineProfile == nil ? nil : sizing.maxContextLength),
            pagedPageSize: preparedBackend?.pagedPoolConfig?.pageSize,
            runtimePolicyEnvironment: environment,
            kvBytesPerToken: processKVBytesPerToken,
            auxiliaryBytesPerToken: assistantStateBytesPerToken,
            auxiliaryTokenGranularity: assistantStateTokenGranularity,
            auxiliaryTokenAllocationPadding: assistantStateTokenAllocationPadding,
            // Sequence-growing target state the engine's admission charges
            // beside KV (Qwen4's QSA indexer envelope): the heartbeat prices it
            // for Qwen4-35B-A3B only (`TruthfulAuxBudget.covers`); Flash-Next,
            // which declares the same envelope, reports as in build 21.
            targetAuxiliaryAllocationSpecs: TruthfulAuxBudget.covers(modelType: modelType)
                ? (servingModel as? any CBv2TargetAuxiliaryAllocationProviding)?.cbv2TargetAuxiliaryAllocationSpecs ?? []
                : [],
            drafterAllocationSpecs: assistantHandle?.drafter?.requestStateAllocationSpecs,
            pricesLoneDrafter: TruthfulAuxBudget.coversLoneDrafter(modelType: modelType, environment: environment),
            // Shared KV ledger: v2 submissions RESERVE their worst-case
            // KV here before engine admission (process-wide gate) and the
            // reservation is what the model-LOAD gate subtracts.
            kvBudget: kvBudget,
            // SSD tier handle for the bridge's pre-submit staging hook,
            // release backstops, and shutdown (closed by `makeBridge` on
            // an engine-init failure so background tasks never leak).
            ssdPrefixCache: ssdPrefixCache,
            ssdHybridCheckpointStore: ssdHybridCheckpointStore,
            residentPrefixCacheEvidence: residentEvidence,
            prefixCacheStatus: prefixCacheStatus,
            prefixCacheConstructionFailure: attentionPreparation.status.failure,
            // GPT-OSS's `vocab_size`: its `auto` tool grammar admits every id
            // below the vocabulary's size (`GPTOSSAutoToolGrammar`).
            logitsWidth: (servingModel as? GPTOSSModel)?.vocabularySize,
            tokenTableRowCount: tokenTableRowCount,
            emitTelemetry: emitTelemetry,
            makeEngine: makeEngine)
        await bridge.installGLM5NextStepSetup(bytes: glm5NextStepSetupBytes)
        // The tokenizer and stop set are slot constants. Prepare the same
        // vocabulary a first Gemma tool request would otherwise build inline.
        // A failure leaves the ordinary request-time fallback intact.
        if constructionPurpose == .serving, tokenizer.toolConstraintContractVerified,
           GemmaAutoToolGrammar.covers(modelType: modelType), ToolCallSchemaGuard.isEnabled,
           GemmaToolFastPath.enabled {
            _ = try? tokenizer.gemmaVocabulary(stopTokenIDs: bridge.stopTokenIds)
        }
        if Inkling2PromptContract.applies(modelType: modelType) {
            // Per-depth warm-up engines on scratch pools (`Inkling2DepthWarmup`);
            // nil for a scripted engine or a slot off the segmented paged pool.
            let depthWarmup = makeEngineOverride != nil ? nil : preparedBackend.flatMap { served in
                EngineV2Factory.inkling2DepthWarmup(
                    model: servingModel, tokenizer: tokenizer.inner, servedBackend: served,
                    drafter: mtpConfig.effectiveEnabled ? assistantHandle?.drafter : nil,
                    servedRows: effectiveMaxConcurrentRequests, kvBudget: kvBudget)
            }
            await bridge.adoptInkling2ShapeWarmup(depthWarmup: depthWarmup)
        }

        do {
            try await bridge.requireServiceableOrdinaryGrant()
        } catch {
            try await GLM5NextRetirement.beforeRelease(bridge)
            EngineV2Factory.emitRefusalTelemetry(
                modelId: modelId, reason: .noKVHeadroom, error: error, emitTelemetry: emitTelemetry)
            throw error
        }
        do {
            try await bridge.glm5NextNativeOwner?.startResidency()
        } catch {
            // The owner retains its model/resources; retain the actual bridge
            // as well so a failed start cannot escape as a published bundle.
            GLM5NextLoadFaultState.retain([bridge])
            throw GLM5NextManagedLoadError.retirementUnproven
        }
        if let residency = Qwen4WiredResidency.prepare(
            modelType: modelType, budget: kvBudget, environment: environment)
        {
            let phase = await bridge.adoptQwen4WiredResidency(
                residency, heartbeat: Qwen4WiredResidency.heartbeatInterval(environment: environment))
            // What runs, not what was asked: none unless the ticket is held.
            let heartbeat = await bridge.qwen4ResidencyHeartbeat
            let heartbeatMs = heartbeat.map { String(Int($0 / .milliseconds(1))) } ?? "off"
            let line = "engine_v2: \(modelId) wired residency \(phase) heartbeat_ms=\(heartbeatMs)"
            logInfo(line)
            Qwen4WiredResidency.slotLogger.info("\(line)")
        } else if let heartbeat = IdleResidencyHeartbeat.heartbeatInterval(environment: environment) {
            if await bridge.adoptIdleResidencyHeartbeat(heartbeat) {
                let heartbeatMs = Int(heartbeat / .milliseconds(1))
                logInfo("engine_v2: \(modelId) idle residency heartbeat_ms=\(heartbeatMs)")
            }
        }
        if Qwen4NetworkPolicy.governs(modelType: modelType), let ceiling = Qwen4NetworkPolicy.processCeiling {
            await bridge.adoptQwen4NetworkCeiling(ceiling)
            Qwen4NetworkPolicy.logger.info("qwen4 network ceiling: \(modelId) at most \(ceiling.limit) network requests at once (counter \(ceiling.counterOn ? "on" : "off")); local use is not limited")
        }

        if deadlineProfile != nil { await bridge.retainDeadlinePostureMonitoring() }
        if startServingTelemetry { await bridge.startSSDPrefixCacheStatsLogger() }
        if bridge.targetAuxiliaryCharge != .zero {
            // The token budget the coordinator's gate first sees for a model
            // whose admission charges target auxiliary buffers
            // (`TruthfulAuxBudget`): figures only.
            let line = TruthfulAuxBudget.slotLine(
                modelId: modelId, slot: await bridge.backendSlotCapacity(),
                auxiliaryBytesPerToken: bridge.targetAuxiliaryCharge.bytesPerToken)
            logInfo(line)
            TruthfulAuxBudget.slotLogger.info("\(line)")
        }
        await bridge.configureMTPStatus(mtpStatus,
            metricsInterval: startServingTelemetry ? .seconds(60) : .zero)
        reportGemmaOptimizations(
            model: servingModel, modelId: modelId,
            emitTelemetry: emitTelemetry, logInfo: logInfo)
        if let store = bridge.ssdHybridCheckpointStore {
            logInfo("engine_v2: \(modelId) checkpoint KV precision \(bridge.kvCheckpointQuantization.rawValue) "
                + "layout=\(store.config.backendLayout)")
        }
        // The engine decides whether its pages can host the bank. The SSD
        // checkpoints were already given up for it, so say when it did not.
        if preparedBackend?.kind == .paged, preparedBackend?.hybridPrefixCache != nil,
            await !bridge.hostsRecurrentBank {
            logWarning(
                "engine_v2: \(modelId) built no recurrent checkpoint bank on paged KV; serving "
                    + "without a prefix tier until \(PrefixCachePolicy.memoryEnvironmentFlag) is unset")
        }
        logInfo(
            "engine_v2: \(modelId) prefix cache "
                + prefixCacheStateDescription(
                    residentEnabled:
                        preparedBackend?.residentPrefixCacheEnabled == true,
                    hybridEnabled: preparedBackend?.hybridPrefixCache != nil,
                    ssdCache: ssdPrefixCache,
                    completeCheckpointEnabled: ssdHybridCheckpointStore != nil))

        let reason = mtpStatus.reason?.rawValue ?? "none"
        let revision = mtpStatus.revision ?? "none"
        logInfo(
            "mtp: model=\(modelId) configured=\(mtpStatus.configured) active=\(mtpStatus.active) "
                + "reason=\(reason) source=\(mtpStatus.source?.rawValue ?? "none") "
                + "revision=\(revision) artifact_bytes=\(mtpStatus.artifactBytes) "
                + "assistant_bytes=\(mtpStatus.assistantBytes)")
        return ProviderEngineBundle(
            bridge: bridge,
            assistant: assistantHandle,
            assistantBytes: mtpStatus.assistantBytes,
            mtpArtifact: prepared.mtpArtifact,
            mtpStatus: mtpStatus)
    }

    /// Full-attention marginal KV rate used by shared request admission and
    /// token-capacity reporting. Production supplies the observed native types
    /// for both backends; shared rows own no storage. Window storage and
    /// recurrent fixed charges are separate from this marginal rate.
    static func slotKVBytesPerToken(
        resolvedKind: EngineV2KVBackendKind,
        pagedPoolDType: String?,
        nativeLayerDTypes: [DType]? = nil,
        pagedPoolConfig: PagedKVPoolConfig? = nil,
        layerKinds: [CBv2LayerKind],
        nominalFP16BytesPerToken: Int,
        servingModelIsGPTOSS: Bool
    ) -> Int {
        if let nativeLayerDTypes {
            if resolvedKind == .paged, let pagedPoolConfig {
                return (try? EngineV2Factory.physicalFullKVBytesPerToken(
                    layerKinds: layerKinds, dtypes: nativeLayerDTypes,
                    config: pagedPoolConfig)) ?? Int.max
            }
            return EngineV2Factory.nativeFullKVBytesPerToken(
                layerKinds: layerKinds, dtypes: nativeLayerDTypes)
        }
        let capability = CBv2PrefixReuseCapability.derive(
            layerKinds: layerKinds,
            backend: .contiguousUnquantized)
        return EngineV2Factory.processKVBytesPerToken(
            nominalFP16BytesPerToken: nominalFP16BytesPerToken,
            fp16FullKVBytesPerToken: capability.fullKVBytesPerToken,
            fullRowsUseFP32:
                resolvedKind == .contiguous && servingModelIsGPTOSS,
            // Only a resolved PAGED backend has pages whose dtype can
            // widen the rate; a contiguous build ignores the knob.
            pagedPoolDType: resolvedKind == .paged ? pagedPoolDType : nil)
    }
}

extension EngineV2SlotFactory {
    /// The MTP configuration a production slot builds before any explicit
    /// offline verification override: the depth policy and request-probe mode
    /// (`MTPAutomaticVerificationPolicy`), the verification envelope and the
    /// sampled acceptance rule.
    static func productionMTPConfig(
        hasAssistant: Bool, usesRequestStatefulDrafter: Bool, modelID: String,
        hasBenchmarkVerificationOverride: Bool, liveKVPrecision: EngineV2KVQuantizationSelection,
        verification: (mode: CBv2MTPVerificationMode, automaticRectangularTokens: Int),
        acceptance: CBv2MTPAcceptance, environment: [String: String] = [:], chipName: String? = nil,
        groupDrafts: Bool = MTPAutomaticVerificationPolicy.gemmaGroupDraftsEnabled
    ) -> CBv2MTPConfig {
        let probe = hasAssistant && acceptance == .exact
            ? MTPAutomaticVerificationPolicy.requestProbeDepth(
                usesRequestStatefulDrafter: usesRequestStatefulDrafter, modelID: modelID,
                hasBenchmarkVerificationOverride: hasBenchmarkVerificationOverride,
                quantizedLiveKV: liveKVPrecision != .native,
                setting: environment[MTPAutomaticVerificationPolicy.gemmaRequestProbeEnvironmentKey]) : nil
        let probedTable = probe == nil ? nil : MTPAutomaticVerificationPolicy.probedDraftTokensByDecodeRows(
            modelID: modelID, chipName: chipName, groupDrafts: groupDrafts)
        let depth = MTPAutomaticVerificationPolicy.draftDepthPolicy(
            usesRequestStatefulDrafter: usesRequestStatefulDrafter, modelID: modelID,
            hasBenchmarkVerificationOverride: hasBenchmarkVerificationOverride, chipName: chipName,
            environment: environment)
        return CBv2MTPConfig(
            enabled: hasAssistant,
            maxDraftTokens: probe == nil ? depth.maximum : MTPAutomaticVerificationPolicy.gemmaQATMaximumDepth,
            maxSpeculativeBatch: probe == nil ? 8 : probedTable?.filter { $0 > 0 }.count ?? 1,
            fixedDraftTokens: probe == nil ? depth.fixed : nil,
            fixedDraftTokensByDecodeRows: probe == nil ? MTPAutomaticVerificationPolicy.fixedDraftTokensByDecodeRows(
                modelID: modelID, chipName: chipName,
                hasBenchmarkVerificationOverride: hasBenchmarkVerificationOverride) : nil,
            verificationMode: verification.mode,
            maxAutomaticRectangularTokens: verification.automaticRectangularTokens,
            acceptance: acceptance,
            maxDraftPromptTokens: MTPAutomaticVerificationPolicy.maxDraftPromptTokens(
                modelID: modelID, chipName: chipName,
                hasBenchmarkVerificationOverride: hasBenchmarkVerificationOverride),
            requestProbeDepth: probe,
            probedDraftTokensByDecodeRows: probedTable)
    }
}
