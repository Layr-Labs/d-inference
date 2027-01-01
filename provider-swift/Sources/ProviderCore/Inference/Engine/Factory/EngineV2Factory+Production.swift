// Copyright © 2026 Eigen Labs.
// Production assembly over an already-loaded serving model. Backend resources
// are prepared before cache construction so reuse follows the backend served.

import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM

/// Construction failures reported by the factory's refusal telemetry.
enum EngineV2ProductionError: Error, CustomStringConvertible {
    case unsupportedModel(String)
    case noKVHeadroom
    case pagedUnavailable(String)
    case invalidPagedPoolDType(String)
    case invalidDecodeStepsBetweenChunks(key: String, value: String, maximum: Int)
    /// The model cuts prompts on a grid the paged pool's prompt write cannot hold.
    case prefillGridUnfit(alignment: Int, pagedPrefillChunk: Int)

    var description: String {
        switch self {
        case .unsupportedModel(let type):
            return "engine_v2: model type \(type) has no CBv2 adapter"
        case .noKVHeadroom:
            return "engine_v2: no KV byte headroom under the unified-memory cap"
        case .pagedUnavailable(let reason):
            return "engine_v2: paged KV backend explicitly requested but "
                + "unavailable — \(reason)"
        case .invalidPagedPoolDType(let raw):
            return "engine_v2: \(EngineV2Factory.pagedPoolDTypeEnvKey)=\"\(raw)\" is not a "
                + "recognized paged page dtype (expected float16 or float32)"
        case .invalidDecodeStepsBetweenChunks(let key, let value, let maximum):
            return "engine_v2: \(key)=\"\(value)\" is not a decode-step count "
                + "(expected an integer from 0 to \(maximum))"
        case .prefillGridUnfit(let alignment, let chunk):
            return "engine_v2: the model cuts prompts into \(alignment)-token cells, and the paged "
                + "pool's prompt write of \(chunk) tokens (the larger of "
                + "\(EngineV2Factory.prefillChunkKey) and \(EngineV2Factory.soloPrefillStripeKey)) "
                + "is not a positive multiple of one"
        }
    }
}

extension EngineV2Factory {
    /// Qualification must measure candidate widths before a reviewed profile
    /// exists. Benchmark construction preserves the requested scheduler width;
    /// native architecture limits and all backend/memory admission still apply.
    /// Service entry points always use the default `.serving` policy.
    public enum ConstructionPurpose: Sendable, Equatable {
        case serving
        case benchmark
    }

    /// Build the same production engine used by serving and benchmark callers.
    /// Use `makeProductionBuild` when the resolved backend metadata is needed.
    public static func makeProductionEngine(
        model: any LanguageModel,
        modelID: String? = nil,
        tokenizer: any MLXLMCommon.Tokenizer,
        kvBytesCapacity: Int,
        maxConcurrentRequests: Int,
        kvBudget: GlobalKVCacheBudget? = nil,
        activationReserveBytes: UInt64? = nil,
        prefixCache: (any CBv2PrefixCache)? = nil,
        residentPrefixCache: CBv2PagedPrefixCacheConfig? = nil,
        hybridPrefixCache: CBv2HybridPrefixCacheConfig? = nil,
        completePrefixCache: (any CBv2CompletePrefixCache)? = nil,
        mtpDrafter: (any CBv2MTPDrafter)? = nil,
        mtpConfig: CBv2MTPConfig = CBv2MTPConfig(),
        kvBackend: EngineV2KVBackendSelection = .auto,
        checkpointQuantization: EngineV2KVQuantizationSelection? = nil,
        maxContextLength: Int? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> any CBv2Engine {
        try makeProductionBuild(
            model: model,
            modelID: modelID,
            tokenizer: tokenizer,
            kvBytesCapacity: kvBytesCapacity,
            maxConcurrentRequests: maxConcurrentRequests,
            kvBudget: kvBudget,
            activationReserveBytes: activationReserveBytes,
            prefixCache: prefixCache,
            residentPrefixCache: residentPrefixCache,
            hybridPrefixCache: hybridPrefixCache,
            completePrefixCache: completePrefixCache,
            mtpDrafter: mtpDrafter,
            mtpConfig: mtpConfig,
            kvBackend: kvBackend,
            checkpointQuantization: checkpointQuantization,
            maxContextLength: maxContextLength,
            environment: environment
        ).engine
    }

    /// The engine and resolved backend metadata used for admission and telemetry.
    public struct ProductionBuild {
        var glm5NextNativeOwner: GLM5NextNativeOperationOwner? = nil
        /// The protected model's enforced context. The bridge advertises it so
        /// over-length requests fail before native admission.
        var glm5NextMaximumContextTokens: Int? = nil
        /// The canonical positions this engine's prefix tiers keep; nil without
        /// the grid or without a tier a continuation can feed.
        var turnContinuationCells: TurnContinuationCells? = nil
        /// The first-token forecast does not model arrival-order prefill.
        var readsPromptsInArrivalOrder = false
        public let engine: any CBv2Engine
        /// Concrete engine residency, including MTP expansion.
        public let fixedRequestBytes: Int
        /// The same immutable watermark supplied to the SDK admission config.
        public let admissionWatermarkFraction: Double?
        public let kvBackendKind: EngineV2KVBackendKind
        /// Policy override or automatic degradation; explicit paged failures throw.
        public let kvBackendFallbackReason: String?
        /// Dtype read from the constructed pool; nil for contiguous storage.
        public let pagedPoolDType: String?
        /// The engine's native Admission owns its complete process charge.
        public let usesProcessMemoryOwner: Bool
        /// Exact engine resolution; nil preserves legacy assistant accounting.
        public let mtpAdmissionResolution: CBv2MTPAdmissionResolution?
        /// The old assistant-only variable term supplied by the slot factory.
        /// A bounded result replaces this term; target charges remain intact.
        public let legacyMTPBytesPerToken: Int
        /// Actual configured scheduler cap after serving and architecture policy.
        /// Zero only for scripted/test builds without construction metadata.
        public let effectiveMaxConcurrentRequests: Int
        /// Resolved physical attention precision; SDK-owned MiMo stays native.
        public let kvQuantization: EngineV2KVQuantizationSelection
        /// Effective complete-checkpoint encoding, independent of live precision.
        public let kvCheckpointQuantization: EngineV2KVQuantizationSelection
        /// Prompt geometry of the scheduler handed to the engine, after serving,
        /// calibration and GLM policy. Nil for scripted/test builds.
        public let prefillGeometry: PrefillGeometry?

        /// Stable spelling consumed by benchmark artifact readers.
        public var resolvedKVBackendDescriptor: String {
            kvBackendFallbackReason.map { "\(kvBackendKind.rawValue) (fallback: \($0))" }
                ?? kvBackendKind.rawValue
        }

        public init(
            engine: any CBv2Engine,
            fixedRequestBytes: Int,
            kvBackendKind: EngineV2KVBackendKind,
            kvBackendFallbackReason: String?,
            pagedPoolDType: String? = nil,
            usesProcessMemoryOwner: Bool = false,
            mtpAdmissionResolution: CBv2MTPAdmissionResolution? = nil,
            legacyMTPBytesPerToken: Int = 0,
            effectiveMaxConcurrentRequests: Int = 0,
            kvQuantization: EngineV2KVQuantizationSelection = .native,
            kvCheckpointQuantization: EngineV2KVQuantizationSelection = .native,
            admissionWatermarkFraction: Double? = nil,
            prefillGeometry: PrefillGeometry? = nil
        ) {
            self.engine = engine
            self.fixedRequestBytes = fixedRequestBytes
            self.admissionWatermarkFraction = admissionWatermarkFraction
            self.kvBackendKind = kvBackendKind
            self.kvBackendFallbackReason = kvBackendFallbackReason
            self.pagedPoolDType = pagedPoolDType
            self.usesProcessMemoryOwner = usesProcessMemoryOwner
            self.mtpAdmissionResolution = mtpAdmissionResolution
            self.legacyMTPBytesPerToken = legacyMTPBytesPerToken
            self.effectiveMaxConcurrentRequests = effectiveMaxConcurrentRequests
            self.kvQuantization = kvQuantization
            self.kvCheckpointQuantization = kvCheckpointQuantization
            self.prefillGeometry = prefillGeometry
        }
    }

    /// Prepare backend resources, then assemble the engine. Slot loading may call
    /// these phases separately to construct a prefix cache for the resolved backend.
    /// `schedulerPolicy` lets a dedicated owner adjust the resolved scheduler
    /// configuration before the backend is sized; nil keeps the production policy.
    public static func makeProductionBuild(
        model: any LanguageModel,
        modelID: String? = nil,
        tokenizer: any MLXLMCommon.Tokenizer,
        kvBytesCapacity: Int,
        maxConcurrentRequests: Int,
        constructionPurpose: ConstructionPurpose = .serving,
        kvBudget: GlobalKVCacheBudget? = nil,
        activationReserveBytes: UInt64? = nil,
        prefixCache: (any CBv2PrefixCache)? = nil,
        residentPrefixCache: CBv2PagedPrefixCacheConfig? = nil,
        hybridPrefixCache: CBv2HybridPrefixCacheConfig? = nil,
        completePrefixCache: (any CBv2CompletePrefixCache)? = nil,
        mtpDrafter: (any CBv2MTPDrafter)? = nil,
        mtpConfig: CBv2MTPConfig = CBv2MTPConfig(),
        kvBackend: EngineV2KVBackendSelection = .auto,
        checkpointQuantization: EngineV2KVQuantizationSelection? = nil,
        maxContextLength: Int? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pagedPreflightOverride: (([CBv2LayerKind]) throws -> Void)? = nil,
        schedulerPolicy: ((inout CBv2SchedulerConfig) -> Void)? = nil
    ) throws -> ProductionBuild {
        let preparedBackend = try prepareProductionBackend(
            model: model,
            modelID: modelID,
            constructionPurpose: constructionPurpose,
            kvBudget: kvBudget,
            kvBytesCapacity: kvBytesCapacity,
            maxConcurrentRequests: maxConcurrentRequests,
            kvBackend: kvBackend,
            maxContextLength: maxContextLength,
            environment: environment,
            residentPrefixCache: drafterBlocksAttentionPrefixReuse(
                drafter: mtpDrafter, mtpConfig: mtpConfig, environment: environment) ? nil : residentPrefixCache,
            hybridPrefixCache: mtpDrafter == nil || mtpDrafter is any CBv2MTPPrefixCheckpointDrafter
                ? hybridPrefixCache : nil,
            nativeKVLayerIndices: EngineV2KVQuantizationPolicy.nativeAssistantAccessLayers(
                layerKinds: (model as? Gemma4TextModel)?.cbv2LayerKinds ?? [],
                gemmaAssistantActive: mtpDrafter != nil && mtpConfig.effectiveEnabled),
            pagedPreflightOverride: pagedPreflightOverride,
            schedulerPolicy: schedulerPolicy)
        let storageQuantization: PagedKVQuantizationConfig?
        if completePrefixCache != nil {
            let requested = try checkpointQuantization ?? EngineV2KVQuantizationPolicy.resolve(
                modelType: model is FlintModel ? "flint" : nil, modelID: modelID ?? "", environment: environment, purpose: .checkpoint)
            if model is FlintModel, requested != .native {
                throw EngineV2KVQuantizationPolicy.Failure.flintRequiresNative
            }
            if model is GLM5NextProtectedModel {
                storageQuantization = CBv2CompleteCheckpointStorageQuantization.resolveGLM5Next(
                    requested.configuration, layerKinds: preparedBackend.layerKinds,
                    pagedConfig: preparedBackend.pagedPoolConfig, assistant: mtpDrafter)
            } else {
                let persistent = mtpDrafter is any CBv2MTPPrefixCheckpointCoding
                    || mtpDrafter is any CBv2MTPRequestStatefulDrafter
                storageQuantization = CBv2CompleteCheckpointStorageQuantization.resolve(
                    requested.configuration, layerKinds: preparedBackend.layerKinds,
                    layerDTypes: preparedBackend.nativeLayerDTypes,
                    pagedConfig: preparedBackend.pagedPoolConfig,
                    hasAssistantState: persistent
                        && !CBv2CompleteCheckpointStorageQuantization.permitsLossyTarget(
                            besideAssistant: mtpDrafter,
                            pagedRecurrent: preparedBackend.kind == .paged
                                && preparedBackend.modelCapabilities.supportsRecurrentCheckpointReuse))
            }
        } else {
            storageQuantization = nil
        }
        return try assembleProductionBuild(
            model: model,
            tokenizer: tokenizer,
            prefixCache: prefixCache,
            completePrefixCache: completePrefixCache,
            checkpointQuantization: storageQuantization,
            maxConcurrentRequests: maxConcurrentRequests,
            mtpDrafter: mtpDrafter,
            mtpConfig: mtpConfig,
            preparedBackend: preparedBackend,
            kvBudget: kvBudget,
            constructionPurpose: constructionPurpose,
            environment: environment)
    }

    /// Consume the prepared resources exactly once. Preserve the scheduler config
    /// used to size the pool; only cache enablement and the template's
    /// message-boundary rule are decided during assembly.
    /// Test seam: `engineShutdownTimeout` replaces the engine loop's default
    /// shutdown bound (`CBv2EngineLoopConfig.shutdownTimeout`); nil keeps it.
    static func assembleProductionBuild(
        model: any LanguageModel,
        tokenizer: any MLXLMCommon.Tokenizer,
        prefixCache: (any CBv2PrefixCache)?,
        completePrefixCache: (any CBv2CompletePrefixCache)? = nil,
        checkpointQuantization: PagedKVQuantizationConfig? = nil,
        maxConcurrentRequests: Int,
        mtpDrafter: (any CBv2MTPDrafter)?,
        mtpConfig: CBv2MTPConfig,
        preparedBackend: ProductionBackendPreparation,
        kvBudget: GlobalKVCacheBudget? = nil,
        constructionPurpose: ConstructionPurpose = .serving,
        checkpointPartition: EngineV2BenchmarkCheckpointPartition = .production,
        templateBoundaryRule: CBv2CanonicalBoundaryRule? = nil,
        engineShutdownTimeout: TimeInterval? = nil,
        layerSubmissionStride: Int? = nil,
        neighborRules: EngineNeighborRules = .none,
        mixedCarryRounds: Bool? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ProductionBuild {
        if glm5NextTarget(model: model) != nil {
            guard let kvBudget,
                kvBudget.memoryHeadroomSnapshot().activationReserveBytes >= UnifiedMemoryCap.defaultActivationReserveBytes else {
                throw EngineV2ProductionError.noKVHeadroom
            }
        }
        var mtpConfig = mtpConfig
        if let protected = model as? GLM5NextProtectedModel {
            // A checkpoint profile only ever accompanies its complete store.
            guard preparedBackend.glm5NextModel === protected,
                prefixCache == nil, !preparedBackend.residentPrefixCacheEnabled,
                preparedBackend.hybridPrefixCache == nil,
                checkpointQuantization == nil || completePrefixCache != nil else {
                throw EngineV2ProductionError.pagedUnavailable("GLM protected execution tuple changed")
            }
            mtpConfig = try protected.resolvedMTPConfiguration(mtpConfig, drafter: mtpDrafter)
            // Also refuse a different store on a previously issued preparation,
            // before its one-shot consumption check can obscure the mismatch.
            try preparedBackend.glm5NextNative?.validateBinding(completePrefixCache: completePrefixCache)
        }
        // Read while the preparation still holds its backend: `consume` hands it over.
        let glm5NextAdmittedCharge = try preparedBackend.glm5NextAdmittedBytesPerContextToken()
        let (backend, caches) = try preparedBackend.consume(
            model: model, maxConcurrentRequests: maxConcurrentRequests,
            completePrefixCache: completePrefixCache, kvBudget: kvBudget)
        let glmNative = preparedBackend.glm5NextNative
        if environment[selectiveKVEnvKey] == "full",
            mtpDrafter != nil || mtpConfig.effectiveEnabled || prefixCache != nil || completePrefixCache != nil {
            throw CBv2KVError.backendIneligible(reason: "Selective KV requires MTP and prefix reuse off")
        }
        try glmNative?.validateBinding(completePrefixCache: completePrefixCache)
        let modelCapabilities = glmNative?.resources.model.cbv2Capabilities ?? preparedBackend.modelCapabilities
        let boundCompletePrefixCache: (any CBv2CompletePrefixCache)?
        if let glmNative { boundCompletePrefixCache = glmNative.resources.completePrefixCache }
        else { boundCompletePrefixCache = completePrefixCache }
        if let violation = EngineV2.backendCapabilityViolation(
            capabilities: modelCapabilities, backend: backend) {
            throw EngineV2ProductionError.pagedUnavailable(violation)
        }
        let effectivePrefixCache = modelCapabilities.supportsPrefixReuse
            && !drafterBlocksAttentionPrefixReuse(drafter: mtpDrafter, mtpConfig: mtpConfig, environment: environment)
            ? prefixCache : nil
        var schedulerConfig = preparedBackend.schedulerConfig
        // A rule only ends grid cells early, so the pool sizing still holds.
        if schedulerConfig.canonicalPrefillGridTokens != nil {
            let requested = schedulerConfig.canonicalBoundaryRule
            if (templateBoundaryRule != nil || (requested == nil && environment[canonicalPrefillGridKey] != nil)),
                requested == nil || requested == templateBoundaryRule,
                !modelCapabilities.requiresFixedPrefillChunkGrid,
                !modelCapabilities.prefillPartitionIgnoresCompany, modelCapabilities.prefillChunkAlignment == nil,
                !((model as? any CBv2HistoricalAttentionCheckpointProviding)?.cbv2RequiresHistoricalPrefillGrid ?? false)
            {
                schedulerConfig.canonicalBoundaryRule = templateBoundaryRule
            } else {
                schedulerConfig.canonicalBoundaryRule = nil
                schedulerConfig.canonicalPrefillGridTokens = nil
            }
        }
        schedulerConfig.enablePrefixCache =
            effectivePrefixCache != nil || preparedBackend.residentPrefixCacheEnabled
                || preparedBackend.hybridPrefixCache != nil
                || completePrefixCache != nil
        schedulerConfig.demandedShortCheckpointMinimumTokens = demandedShortCheckpointMinimumTokens(
            model: model, backend: preparedBackend.kind, store: completePrefixCache,
            constructionPurpose: constructionPurpose, checkpointPartition: checkpointPartition,
            environment: environment)
        schedulerConfig.demandedCheckpointPartitionIncludesLongPrompts =
            benchmarkDemandedCheckpointPartitionIncludesLongPrompts(
                model: model, backend: preparedBackend.kind, store: completePrefixCache,
                constructionPurpose: constructionPurpose, checkpointPartition: checkpointPartition)
        schedulerConfig.demandedCaptureBoundaryMinimumTokens = demandedCaptureBoundaryMinimumTokens(
            model: model, store: completePrefixCache)
        schedulerConfig.demandedLatestCheckpointMinimumTokens = demandedLatestCheckpointMinimumTokens(
            model: model, backend: preparedBackend.kind, store: completePrefixCache,
            environment: environment)
        let processOwner: (any CBv2ProcessMemoryOwner)?
        if let glmNative {
            guard glmNative.resources.backend === backend,
                glmNative.resources.backend.pool.bytesMaterialized == 0,
                glmNative.resources.backend.bytesReserved == 0,
                !glmNative.scope.snapshot.isRetainedFault else {
                throw EngineV2ProductionError.pagedUnavailable("GLM protected backend was consumed before engine admission")
            }
            processOwner = glmNative.resources.processMemoryOwner
        } else if preparedBackend.kind == .paged, let kvBudget {
            // Binding after any slab/request allocation would lose the required
            // reserve-before-allocation boundary. Contiguous keeps its existing
            // bridge claim until its actual backing coverage is implemented.
            guard let paged = backend as? PagedKVBackend,
                paged.pool.config.segmentSizeBytes != nil,
                paged.pool.config.layerDTypes != nil,
                paged.pool.bytesMaterialized == 0, paged.bytesReserved == 0
            else {
                throw EngineV2ProductionError.pagedUnavailable(
                    "process memory ownership requires an empty segmented paged backend")
            }
            processOwner = kvBudget.makeEngineMemoryOwner()
        } else {
            processOwner = nil
        }
        var admissionConfig = try (backend as? PagedKVBackend)?.pool.admissionStorageConfig(
            AdmissionV2.Config()) ?? AdmissionV2.Config()
        if preparedBackend.kind == .contiguous {
            admissionConfig.layerElementBytes = preparedBackend.nativeLayerDTypes.map(\.size)
        }
        if glmNative != nil {
            admissionConfig.watermarkFraction = glm5NextAdmissionWatermarkFraction
        }
        let steppable: any CBv2SteppableModel
        let cacheProvider: any CBv2LayerCacheProvider
        if let glmNative {
            steppable = glmNative.resources.model
            cacheProvider = glmNative.resources.cacheProvider
        } else if let target = glm5NextTarget(model: model) {
            let root = model as? GLM5NextModel
            steppable = GLM5NextSteppableModel(target: target, root: root)
            if let paged = backend as? PagedKVBackend {
                cacheProvider = try GLM5NextCausalCacheBank(target: target, root: root,
                    backend: paged, caches: caches)
            } else {
                cacheProvider = CBv2LayerCacheBank(caches: caches)
            }
        } else {
            steppable = steppableModel(model)
            // Inkling 2's images are ordinary causal tokens at scalar
            // positions: its paged bank admits causal media spans, which
            // no other model's bank does.
            cacheProvider = CBv2LayerCacheBank(caches: caches, permitsCausalMedia: model is MLXVLM.Inkling2VLM)
        }
        var loopConfig = CBv2EngineLoopConfig(useLegacyRequestTimeout: Self.legacyRequestTimeoutEnabled())
        if let engineShutdownTimeout { loopConfig.shutdownTimeout = engineShutdownTimeout }
        GemmaLayerSubmission.apply(layerSubmissionStride, to: &loopConfig)
        neighborRules.apply(to: &loopConfig)
        loopConfig.mtpMixedCarryRounds = mixedCarryRounds
        let engine = EngineV2(
            model: steppable,
            layerKinds: preparedBackend.layerKinds,
            backend: backend,
            cacheProvider: cacheProvider,
            sampler: CBv2DefaultSampler(),
            detokenizerFactory: IncrementalDetokenization.makeDetokenizerFactory(
                tokenizer: tokenizer, nativeCompletionTracking: glmNative != nil,
                environment: environment,
                fallbackBatchPush: Qwen4DetokBatch.enabled(
                    modelType: EngineV2Factory.qwen4ModelType(model),
                    environment: environment)),
            schedulerConfig: schedulerConfig,
            loopConfig: loopConfig,
            admissionConfig: admissionConfig,
            prefixCache: effectivePrefixCache,
            hybridPrefixCache: preparedBackend.hybridPrefixCache,
            completePrefixCache: boundCompletePrefixCache,
            checkpointQuantization: checkpointQuantization,
            completeCheckpointKVDTypes: preparedBackend.nativeLayerDTypes,
            mtpDrafter: mtpDrafter,
            mtpConfig: mtpConfig,
            processMemoryOwner: processOwner,
            nativeCompletionTracking: glmNative != nil,
            nativeExecutionContract: glmNative?.resources.contract,
            glm5NextAdmittedBytesPerContextToken: glm5NextAdmittedCharge,
            // The serving model's tables, which slot loading has checked
            // against its tokenizer (`EngineV2TokenIDBounds`).
            tokenTableRowCount: CBv2TokenTables.of(model)?.rowCount)
        let glmOwner: GLM5NextNativeOperationOwner?
        if let glmNative, let protected = model as? GLM5NextProtectedModel {
            glmOwner = GLM5NextNativeOperationOwner(model: protected, resources: glmNative, engine: engine)
        } else { glmOwner = nil }
        // Direct makeProductionEngine callers discard the build metadata.
        // Refuse here as well as in makeBridge, before an unusable engine can
        // escape. No request has been submitted; construction owners unwind.
        if case .unavailable(let reason)? = engine.resolvedMTPAdmission {
            if let glmOwner { throw GLM5NextNativeConstructionFailure(owner: glmOwner, cause: reason) }
            throw reason
        }
        if let glmNative, let glmOwner {
            do {
                try glmNative.validateBinding(completePrefixCache: engine.completePrefixCache)
                if let refusal = glm5NextActivationRefusal(
                    mtpInactiveReason: engine.mtpInactiveReason,
                    pagedAttentionWorkInactiveReason: engine.pagedAttentionWorkInactiveReason,
                    nativeCompletionFault: engine.nativeCompletionFault?.reason.rawValue,
                    scheduler: preparedBackend.schedulerConfig) {
                    throw EngineV2ProductionError.pagedUnavailable(refusal)
                }
            } catch { throw GLM5NextNativeConstructionFailure(owner: glmOwner, cause: error) }
        }
        var build = ProductionBuild(
            engine: engine,
            fixedRequestBytes: engine.resolvedFixedBytesPerRequest,
            kvBackendKind: preparedBackend.kind,
            kvBackendFallbackReason: preparedBackend.fallbackReason,
            pagedPoolDType: preparedBackend.pagedPoolDType,
            usesProcessMemoryOwner: processOwner != nil,
            mtpAdmissionResolution: engine.resolvedMTPAdmission,
            legacyMTPBytesPerToken: mtpDrafter?.requestStateBytesPerToken ?? 0,
            effectiveMaxConcurrentRequests: preparedBackend.effectiveMaxConcurrentRequests,
            kvQuantization: preparedBackend.kvQuantization,
            kvCheckpointQuantization: engine.completePrefixCache == nil ? .native
                : checkpointQuantization.flatMap { configuration in
                    EngineV2KVQuantizationSelection.allCases.first { $0.configuration == configuration }
                } ?? preparedBackend.kvQuantization,
            admissionWatermarkFraction: admissionConfig.watermarkFraction,
            prefillGeometry: PrefillGeometry(scheduler: schedulerConfig))
        build.glm5NextNativeOwner = glmOwner
        build.readsPromptsInArrivalOrder = schedulerConfig.arrivalOrderShortPromptTokens != nil
        if glmOwner != nil {
            build.glm5NextMaximumContextTokens = (model as? GLM5NextProtectedModel)?.maximumContextLength
        } else if let grid = schedulerConfig.canonicalPrefillGridTokens,
            engine.hybridPrefixCache != nil || engine.completePrefixCache != nil {
            // A complete store answers the lookup first, so its positions decide.
            build.turnContinuationCells = TurnContinuationCells(
                gridTokens: grid, boundaryRule: schedulerConfig.canonicalBoundaryRule,
                residentBank: engine.completePrefixCache == nil)
        }
        return build
    }
}

extension EngineV2Factory {
    /// Request-stateful drafters without prefix checkpoint restoration (e.g. DFlash)
    /// must observe every prompt token from position 0, so attention-only prefix
    /// reuse tiers stay off.
    static func drafterBlocksAttentionPrefixReuse(
        drafter: (any CBv2MTPDrafter)?,
        mtpConfig: CBv2MTPConfig, environment: [String: String]
    ) -> Bool {
        blocksAttentionPrefixReuse(stateful: drafter is any CBv2MTPRequestStatefulDrafter,
            restoresPrefix: drafter is any CBv2MTPPrefixCheckpointDrafter,
            enabled: mtpConfig.effectiveEnabled, environment: environment)
    }

    static func blocksAttentionPrefixReuse(stateful: Bool, restoresPrefix: Bool,
        enabled: Bool, environment: [String: String]) -> Bool {
        enabled && stateful && !restoresPrefix && environment["DARKBLOOM_MTP_STATEFUL_PREFIX_GUARD"] != "0"
    }
}

extension EngineV2Factory {
    /// The engine's view of an ordinary (not GLM) target. Muse Glimmer takes
    /// its own adapter: it is the one on which the round driver accepts a
    /// request-stateful drafter for an attention-only target, and its prompt
    /// forward keeps the drafter's hidden rows. It wraps the same model and
    /// forwards plain decode and prefill to the same calls, so without a
    /// drafter it serves the same tokens.
    static func steppableModel(_ model: any LanguageModel) -> any CBv2SteppableModel {
        if let glimmer = model as? MuseGlimmerTextModel { return MuseGlimmerCBv2Adapter(glimmer) }
        return CBv2SteppableLanguageModelAdapter(model)
    }
}
