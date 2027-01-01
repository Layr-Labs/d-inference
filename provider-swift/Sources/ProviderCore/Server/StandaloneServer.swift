/// Standalone HTTP server for local/standalone mode.
///
/// Serves OpenAI-compatible inference requests directly without a coordinator.
/// HTTP routing, request decoding, SSE formatting, and non-streaming response
/// assembly are delegated to the upstream `MLXLMServer` library via
/// ``MLXServerApplication/buildRouter(service:)``. This file keeps only the
/// Darkbloom-specific policy layer:
///
///   * Multi-model LRU + idle eviction
///   * Memory-headroom gating before a load
///   * Reservation counters that block eviction of in-flight models
///   * v2 slot construction (v0.7.5 ONE ENGINE): the SAME sizing snapshot →
///     KV re-slice → `EngineV2SlotFactory.makeProductionBridge` path the
///     `ProviderLoop` uses, against this server's own shared
///     `GlobalKVCacheBudget`. There is no legacy `BatchScheduler` here
///     anymore; a model whose family has no CBv2 adapter is dropped from
///     the catalog at construction (fail loud, mirrored CLI-side in
///     `darkbloom start --local`).
///
/// HTTP wiring (Hummingbird application builder + `CORSResponder` +
/// OpenAI-shaped error envelope) lives in
/// ``StandaloneServer+HTTP.swift`` so this file can focus on the
/// model lifecycle.
///
/// Endpoints served by the upstream router include `/health`, `/v1/models`,
/// `/v1/chat/completions`, `/v1/completions`, `/v1/responses*`, `/tokenize`,
/// `/detokenize`, `/apply-template`, plus `/metrics` and `/props`.
///
/// KV-grant serialization note: unlike the `ProviderLoop` (whose idle
/// monitor unloads from an independent task and therefore needs the
/// re-slice gate), EVERY grant mutation here — load-side shrink/build and
/// evict-side regrow — happens inside the `isLoadingAny` critical section
/// (eviction only runs from the load path), so the load gate itself is the
/// re-slice serialization and `Σ(grants) ≤ fleet budget` holds throughout.

import Darwin
import Foundation
import Hummingbird
import MLX
import MLXLMCommon
import MLXLMServer
import os

enum StandaloneServerError: Error, LocalizedError {
    case modelNotFound(String)
    case capacityUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .modelNotFound(let id): return "Model '\(id)' not found locally"
        case .capacityUnavailable(let message): return message
        }
    }
}

// MARK: - Public API

/// Configuration for the standalone server.
public struct StandaloneServerConfig: Sendable {
    public let port: UInt16
    public let host: String
    public let maxCachedModels: Int
    /// Bearer token required on every inference route (direct/local mode).
    /// nil = no auth (library default / explicit `--no-auth`).
    public let authToken: String?
    /// True when local API-key authentication is active (false under `--no-auth`).
    public var requiresAuth: Bool { LocalAuthPolicy.requiresAuth(token: authToken) }
    public let runtimeCapabilities: Set<ProviderRuntimeCapability>
    /// Host hardware snapshot used for separate local-only hardware checks
    /// (`MuseGlimmerLocalHardwareRequirement`) without claiming network
    /// attestation capabilities (`muse_glimmer_v1`).
    public let hardware: HardwareInfo?
    /// Box-wide concurrent-decode cap per v2 engine
    /// (`[backend] engine_v2_max_concurrent`), bounded by the resolved profile. Defaults to
    /// ``BackendSettings/defaultEngineV2MaxConcurrent`` rather than a literal:
    /// a third independent copy of the fleet default is exactly how the
    /// memberwise/decode pair drifted in v0.8.0.
    public let engineV2MaxConcurrent: UInt64
    public let engineV2MaxConcurrentIsExplicit: Bool
    /// `[backend] regrow_idle_unload`: whether a regrow may unload an idle
    /// model when the durable budget can't keep every model's floor.
    public let regrowIdleUnload: Bool
    /// Per-model overrides (`engine_v2_max_concurrent_by_model`).
    public let engineV2MaxConcurrentByModel: [String: UInt64]
    /// CBv2 KV-backend selection (`[backend] engine_v2_kv_backend`):
    /// "auto" | "paged" | "contiguous". See `EngineV2KVBackendPolicy`.
    public let engineV2KVBackend: String
    /// Per-model overrides (`engine_v2_kv_backend_by_model`).
    public let engineV2KVBackendByModel: [String: String]
    public let engineV2KVQuantization: String
    public let engineV2KVQuantizationByModel: [String: String]
    public let engineV2KVCheckpointQuantization: String
    public let engineV2KVCheckpointQuantizationByModel: [String: String]
    public let prefillDeadlineMode: PrefillDeadlineMode?
    /// MTP policy inherited from provider config, including exact Gemma QAT.
    /// External assistants download asynchronously through the configured catalog.
    public let mtpMode: MTPMode
    public let mtpDrafterPath: String?
    /// MTP draft acceptance (`[backend] mtp_acceptance`, nil = not set →
    /// `exact`) and its per-model table. See `MTPAcceptancePolicy`.
    public let mtpAcceptance: String?
    public let mtpAcceptanceByModel: [String: String]
    public let coordinatorURL: String
    /// The local router (`LocalRouter`); nil serves this Mac's engine only.
    public let router: LocalRouterConfig?

    public init(
        port: UInt16 = BuildEnvironment.current.defaultLocalPort,
        host: String = "127.0.0.1",
        maxCachedModels: Int = 3,
        authToken: String? = nil,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        hardware: HardwareInfo? = nil,
        engineV2MaxConcurrent: UInt64? = nil,
        engineV2MaxConcurrentByModel: [String: UInt64] = [:],
        engineV2KVBackend: String = "auto",
        engineV2KVBackendByModel: [String: String] = [:],
        engineV2KVQuantization: String = "native",
        engineV2KVQuantizationByModel: [String: String] = [:],
        engineV2KVCheckpointQuantization: String = "balanced",
        engineV2KVCheckpointQuantizationByModel: [String: String] = [:],
        prefillDeadlineMode: PrefillDeadlineMode? = nil,
        mtpMode: MTPMode = .auto,
        mtpDrafterPath: String? = nil,
        mtpAcceptance: String? = nil,
        mtpAcceptanceByModel: [String: String] = [:],
        coordinatorURL: String = CoordinatorSettings().url,
        router: LocalRouterConfig? = nil,
        regrowIdleUnload: Bool = false
    ) {
        self.regrowIdleUnload = regrowIdleUnload
        self.port = port
        self.host = host
        self.maxCachedModels = max(1, maxCachedModels)
        self.authToken = authToken
        self.runtimeCapabilities = runtimeCapabilities
        self.hardware = hardware
        self.engineV2MaxConcurrent = engineV2MaxConcurrent ?? BackendSettings.defaultEngineV2MaxConcurrent
        self.engineV2MaxConcurrentIsExplicit = engineV2MaxConcurrent != nil
        self.engineV2MaxConcurrentByModel = engineV2MaxConcurrentByModel
        self.engineV2KVBackend = engineV2KVBackend
        self.engineV2KVBackendByModel = engineV2KVBackendByModel
        self.engineV2KVQuantization = engineV2KVQuantization
        self.engineV2KVQuantizationByModel = engineV2KVQuantizationByModel
        self.engineV2KVCheckpointQuantization = engineV2KVCheckpointQuantization
        self.engineV2KVCheckpointQuantizationByModel = engineV2KVCheckpointQuantizationByModel
        self.prefillDeadlineMode = prefillDeadlineMode
        self.mtpMode = mtpMode
        self.mtpDrafterPath = mtpDrafterPath
        self.mtpAcceptance = mtpAcceptance
        self.mtpAcceptanceByModel = mtpAcceptanceByModel
        self.coordinatorURL = coordinatorURL
        self.router = router
    }
}

let standaloneLogger = Logger(
    subsystem: BuildEnvironment.current.serviceLogSubsystem,
    category: "StandaloneServer"
)

public actor StandaloneServer {
    nonisolated let responseTracker = LocalResponseTracker()
    var lifecycleDraining = false
    var lifecycleControlTask: Task<Void, Never>?
    var lifecycleDrainTask: Task<ProviderDrainStatus, Never>?
    var lifecycleCommandID: String?
    var lifecycleStatus = ProviderDrainStatus()
    /// Only me's background service: its update cycle (`StandaloneServer+AutoUpdate`) and idle unload
    /// (`StandaloneServer+IdleUnload`).
    var autoUpdateTask: Task<Void, Never>?
    var updateSession: SelfUpdater.UpdateSession?
    var stagedUpdateBundle: SelfUpdater.StagedBundle?
    var updateDraining = false
    /// The lifecycle drain request in force when the update's drain began (`lifecycleCommandID`).
    var updateDrainLifecycleCommand: String?
    var idleUnloadTask: Task<Void, Never>?

    /// One resident model: its v2 bridge, loaded container (the VLM owns both
    /// vision and the exact text tower served by the bridge), and KV sizing
    /// facts. Mirrors `ProviderLoop.ModelSlot`.
    struct CachedSlot: Sendable {
        let bundle: ProviderEngineBundle
        var bridge: EngineV2Bridge { bundle.bridge }
        let modelContainer: ProviderModelContainer
        var container: MLXLMCommon.ModelContainer? { modelContainer.autoregressive }
        let tokenizer: TokenizerHandle
        let modelType: String?
        let isVLM: Bool
        let sizing: SlotSizingSnapshot
        /// Verified load identity, retained independently of cache eligibility.
        let modelArtifactSHA256: String?
        let cacheEligibleWeightHash: String?
        /// Keeps the model's verified files registered for later reads.
        var verifiedLoad: VerifiedLocalLoad?
        var lastUsedAt: ContinuousClock.Instant
        /// When this slot's model was loaded (a load also sets `lastUsedAt`,
        /// so it defaults to that; an MTP upgrade keeps the original's). The
        /// regrow's LRU breaks an exact tie by it.
        let loadedAt: ContinuousClock.Instant

        init(
            bundle: ProviderEngineBundle,
            container: MLXLMCommon.ModelContainer,
            tokenizer: TokenizerHandle,
            modelType: String?,
            isVLM: Bool,
            sizing: SlotSizingSnapshot,
            lastUsedAt: ContinuousClock.Instant,
            modelArtifactSHA256: String? = nil,
            cacheEligibleWeightHash: String? = nil,
            loadedAt: ContinuousClock.Instant? = nil
        ) {
            self.init(bundle: bundle, modelContainer: .autoregressive(container), tokenizer: tokenizer,
                modelType: modelType, isVLM: isVLM, sizing: sizing, lastUsedAt: lastUsedAt,
                modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash, loadedAt: loadedAt)
        }

        init(
            bundle: ProviderEngineBundle,
            modelContainer: ProviderModelContainer,
            tokenizer: TokenizerHandle,
            modelType: String?,
            isVLM: Bool,
            sizing: SlotSizingSnapshot,
            lastUsedAt: ContinuousClock.Instant,
            modelArtifactSHA256: String? = nil,
            cacheEligibleWeightHash: String? = nil,
            loadedAt: ContinuousClock.Instant? = nil
        ) {
            self.loadedAt = loadedAt ?? lastUsedAt
            self.bundle = bundle
            self.modelContainer = modelContainer
            self.tokenizer = tokenizer
            self.modelType = modelType
            self.isVLM = isVLM
            self.sizing = sizing
            self.lastUsedAt = lastUsedAt
            self.modelArtifactSHA256 = modelArtifactSHA256
            self.cacheEligibleWeightHash = cacheEligibleWeightHash
        }

        init(
            bridge: EngineV2Bridge,
            container: MLXLMCommon.ModelContainer,
            tokenizer: TokenizerHandle,
            modelType: String?,
            isVLM: Bool,
            sizing: SlotSizingSnapshot,
            lastUsedAt: ContinuousClock.Instant,
            modelArtifactSHA256: String? = nil,
            cacheEligibleWeightHash: String? = nil
        ) {
            self.init(
                bundle: ProviderEngineBundle(targetOnly: bridge),
                container: container,
                tokenizer: tokenizer,
                modelType: modelType,
                isVLM: isVLM,
                sizing: sizing,
                lastUsedAt: lastUsedAt,
                modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash)
        }
    }

    /// Test hooks: scripted engine builder + deterministic machine memory
    /// for the re-slice budget + injectable telemetry sink. Mirrors
    /// `ProviderLoop.EngineV2SlotHooks`; nil in production.
    struct V2TestHooks: Sendable {
        let physicalMemoryBytes: UInt64?
        /// Overrides the process-wide GLM retained-owner charge in the fleet budget (nil ⇒ the live charge). Tests
        /// pin it: a charge another test in the same process left retained would otherwise shrink their budget.
        let retainedResidentBytes: UInt64?
        let measuredKVHeadroomBytes: UInt64?
        let emitTelemetry: (@Sendable (TelemetryEvent) -> Void)?
        let beforeWeightLoad: (@Sendable (String) async throws -> Void)?
        let assistantLoader: (any ProviderMTPAssistantLoading)?
        let computeWeightHash: (@Sendable (URL, String) -> String?)?
        let onModelArtifactSHA256: (@Sendable (String?) -> Void)?
        let onCacheEligibleWeightHash: (@Sendable (String?) -> Void)?
        let clearMemoryCache: (@Sendable () -> Void)?
        /// Deterministic suspension after an idle-eviction activity probe.
        /// Tests can replace/reserve the slot before selection is committed.
        let afterEvictionActivityProbe: (@Sendable (String) async -> Void)?
        /// Stands in for `ClusterGPUHold.productionServesHere`, the load's production guard.
        let productionServes: (@Sendable () -> String?)?
        /// Overrides the live GPU limit a GLM residency set's KV budget is held to; with
        /// `physicalMemoryBytes` pinned and this nil, no limit applies.
        let gpuLimit: GLM5NextGPULimitKVBudget.GPULimit?
        /// Observes each newcomer's GLM rows reference (nil for other families).
        let onGLMRowsReference: (@Sendable (String, Int?) -> Void)?
        let makeEngine: @Sendable (String, Int) throws -> any CBv2Engine

        init(
            physicalMemoryBytes: UInt64? = nil,
            retainedResidentBytes: UInt64? = nil,
            measuredKVHeadroomBytes: UInt64? = nil,
            emitTelemetry: (@Sendable (TelemetryEvent) -> Void)? = nil,
            beforeWeightLoad: (@Sendable (String) async throws -> Void)? = nil,
            assistantLoader: (any ProviderMTPAssistantLoading)? = nil,
            computeWeightHash: (@Sendable (URL, String) -> String?)? = nil,
            onModelArtifactSHA256: (@Sendable (String?) -> Void)? = nil,
            onCacheEligibleWeightHash: (@Sendable (String?) -> Void)? = nil,
            clearMemoryCache: (@Sendable () -> Void)? = nil,
            afterEvictionActivityProbe: (@Sendable (String) async -> Void)? = nil,
            productionServes: (@Sendable () -> String?)? = nil,
            gpuLimit: GLM5NextGPULimitKVBudget.GPULimit? = nil,
            onGLMRowsReference: (@Sendable (String, Int?) -> Void)? = nil,
            makeEngine: @escaping @Sendable (String, Int) throws -> any CBv2Engine
        ) {
            self.physicalMemoryBytes = physicalMemoryBytes
            self.retainedResidentBytes = retainedResidentBytes
            self.measuredKVHeadroomBytes = measuredKVHeadroomBytes
            self.emitTelemetry = emitTelemetry
            self.beforeWeightLoad = beforeWeightLoad
            self.assistantLoader = assistantLoader
            self.computeWeightHash = computeWeightHash
            self.onModelArtifactSHA256 = onModelArtifactSHA256
            self.onCacheEligibleWeightHash = onCacheEligibleWeightHash
            self.clearMemoryCache = clearMemoryCache
            self.afterEvictionActivityProbe = afterEvictionActivityProbe
            self.productionServes = productionServes
            self.gpuLimit = gpuLimit
            self.onGLMRowsReference = onGLMRowsReference
            self.makeEngine = makeEngine
        }
    }

    /// Internal access so the +HTTP extension can read host/port
    /// when constructing the Hummingbird application.
    let config: StandaloneServerConfig
    var slots: [String: CachedSlot] = [:]
    var startupReading = StartupWeightReading()
    /// `darkbloom status`'s answers in progress (`StandaloneServer+RunningRequests`).
    var runningRequestTracker = RunningRequestProgressTracker()
    var runningRequestsSample: (requests: [DaemonState.RunningRequest], at: TimeInterval)?
    let nativeMiMoRegistry: MiMoV26NativeLoadRegistry
    var nativeMiMoLifecycle: StandaloneNativeMiMoLifecycle = .unopened
    var nativeMiMoLoads: [String: StandaloneNativeMiMoLoad] = [:]
    var nativeMiMoLoadGateID: UUID?
    var nativeMiMoTestHooks: StandaloneNativeMiMoTestHooks?
    var nativeMiMoStopWaiters: [CheckedContinuation<Void, Never>] = []
    private var qwen4MemoryRetirement: NativeMemoryRetirementWindow?
    /// As `ProviderLoop.loadMemoryRetirement`.
    private var loadMemoryRetirement: NativeMemoryRetirementWindow?
    var modelsLoading: Set<String> = []
    var verifiedLoadTestHooks: VerifiedLocalLoad.TestHooks?
    private var pendingLoadLeases: [String: PendingModelLoadLease] = [:]
    /// A `setModels` update that arrived while a load was in flight: the
    /// serving set is part of the activation-reserve basis, and that load
    /// passed its gate against the CURRENT floor, so the whole update waits
    /// for the load to finish (either completion path applies it).
    private var pendingModelsUpdate: [ModelInfo]?
    /// Monotonic stamp on every reserve push to the KV budget actor (as
    /// `ProviderLoop.activationReserveEpoch`): cross-actor delivery is not
    /// FIFO, and a stale lower-floor push must never land after a newer one.
    private var activationReserveEpoch: UInt64 = 0
    var loadingWaiters: [String: [CheckedContinuation<Void, any Error>]] = [:]
    var isLoadingAny: Bool = false
    var loadGateWaiters: [CheckedContinuation<Void, Never>] = []
    var slotReservations: [String: Int] = [:]
    var evictingModels: Set<String> = []
    var models: [ModelInfo]
    private var serverTask: Task<Void, Never>?
    /// Same actual service task across every pending native-stop retry. A
    /// cancelled task remains owned until its real result has been joined.
    private var stoppingServiceTask: Task<Void, Never>?
    // INTERNAL default-nil observations only: neither hook supplies/replaces a
    // Task or completion result. The exit tail runs inside the actual service.
    private var nativeServiceExitTailForTesting: (@Sendable () async -> Void)?
    private var nativeServiceJoinEnteredForTesting: (@Sendable () -> Void)?
    private var nativeServiceJoinedForTesting: (@Sendable () -> Void)?
    var shutdownTask: Task<Void, Never>?
    /// Periodic driver for the proactive MLX buffer-pool sweep. ProviderLoop
    /// drives the same sweep from its capacity-refresh tick; the standalone
    /// path has no such tick, so it runs its own. Without one, freed
    /// KV/activation buffers accumulate in MLX's cache under sustained local
    /// serving and are only returned to the OS on unload/shutdown.
    private var kvSweepTask: Task<Void, Never>?
    /// Releases the RAM-only prefix tier on an OS memory-pressure warning or
    /// critical, as the provider loop's monitor does.
    private(set) var memoryPressureMonitor: MemoryPressureMonitor?
    /// Sweep cadence. Fixed (ProviderLoop derives its cadence from
    /// heartbeat/2; there is no heartbeat here); the reclaimer itself
    /// rate-limits and threshold-gates, so this only bounds reaction
    /// latency. Tests lower it via `setKVSweepIntervalForTesting`.
    private var kvSweepInterval: Duration = .seconds(5)
    enum LifecycleState {
        case stopped
        case running
        case stopping
    }
    var lifecycleState: LifecycleState = .stopped
    let kvBudget: GlobalKVCacheBudget
    var specDecFunnel: SpecDecArtifactFunnel
    var mtpStagingReservations = MTPStagingReservations()
    var mtpAdmissionDrains = MTPAdmissionDrains()
    /// `[backend] regrow_idle_unload`: whether a regrow may unload an idle
    /// survivor when the durable budget can't keep every floor. Default off.
    var regrowIdleUnloadEnabled = false
    /// The last regrow's shortfall (`RegrowPlan.shortfallBytes`), for tests.
    var lastRegrowShortfallBytes: Int?
    #if DEBUG
    /// Test seam: awaited at each `RegrowHoldPoint` (`setRegrowHoldForTesting`).
    var regrowHoldForTesting: (@Sendable (RegrowHoldPoint) async -> Void)?
    #endif
    /// Idle models a regrow chose to unload: ceiling 0, their eviction queued
    /// behind the load gate. `acquireModel` refuses them. Not survivors of any
    /// later regrow.
    var regrowPendingUnload: Set<String> = []
    /// The queued regrow evictions; each one removes itself when it ends
    /// (`awaitRegrowUnloadsForTesting` waits for them).
    var regrowUnloadTasks: [UUID: Task<Void, Never>] = [:]
    #if DEBUG
    /// Test seam: while set, queued regrow evictions wait (`holdRegrowUnloadsForTesting`).
    var regrowUnloadHeld = false
    #endif
    var mtpUpgradeMonitorTask: Task<Void, Never>?
    var mtpUpgradeTransitions: Set<String> = []
    var mtpUpgradeWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Phase 3: global disk accountant (process-wide, shared across models).
    /// Kept on the v2 path for its crash-sweep of stale on-disk KV from
    /// older (legacy-engine) versions; the v2 engine itself never persists.
    /// Test hooks (see `V2TestHooks`); nil in production.
    var v2TestHooks: V2TestHooks?
    #if DEBUG
        /// GLM fault-path seam: observes the real built native bridge and can
        /// force the post-build headroom verdict false. It never replaces
        /// engine construction (unlike `V2TestHooks.makeEngine`).
        var glm5NextPostBuildProbeForTesting: (@Sendable (EngineV2Bridge) async throws -> Bool)?
    #endif
    /// Bind status, set by Hummingbird's onServerRunning (success) or the server
    /// task's catch (failure). `waitUntilBound` reads these — the authoritative
    /// "did WE bind the port" signal, not an HTTP probe a foreign process on the
    /// same port could answer.
    private var didBind = false
    private var bindFailed = false

    public init(
        config: StandaloneServerConfig = StandaloneServerConfig(),
        models: [ModelInfo] = []
    ) {
        self.init(config: config, models: models, kvBudgetForTesting: nil)
    }

    init(
        config: StandaloneServerConfig = StandaloneServerConfig(),
        models: [ModelInfo] = [], kvBudgetForTesting: GlobalKVCacheBudget?,
        nativeMiMoRegistryForTesting: MiMoV26NativeLoadRegistry? = nil
    ) {
        self.config = config
        self.regrowIdleUnloadEnabled = config.regrowIdleUnload
        self.nativeMiMoRegistry = nativeMiMoRegistryForTesting ?? .shared
        // Architecture-derived supported set (v0.7.5 fail-loud): the v2
        // engine is the ONLY engine, so a model whose family has no CBv2
        // adapter can never serve — advertising it would invite requests
        // that always fail. Mirrors `ProviderLoop.init`; the CLI
        // (`darkbloom start --local`) applies the same filter with an
        // operator-facing error and refuses to start when nothing remains.
        let served = Self.filterSupported(
            models, runtimeCapabilities: config.runtimeCapabilities, hardware: config.hardware, mtpMode: config.mtpMode)
        self.models = served
        // The standalone serving set is static (only configured models
        // load), so the per-model activation reserve resolves once here —
        // the same measured floors the network provider carves, so a tight
        // box the coordinator path admits is admitted locally too.
        self.kvBudget = kvBudgetForTesting ?? GlobalKVCacheBudget(
            activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
                modelIDs: served.map(\.id)))
        self.specDecFunnel = SpecDecArtifactFunnel(
            resolver: SpecDecResolver(),
            catalog: SpecDecCatalogLookup(coordinatorURL: config.coordinatorURL))
        // Pin the MLX memory ceiling before any model weights load on this path
        // (the coordinator path does this in ProviderLoop.startMemoryProtection).
        MLXMemoryGuard.configureOnce()
    }

    /// Drop models without a CBv2 adapter from the served catalog, with a
    /// WARN naming each so the operator sees why a model on disk is absent
    /// from `/v1/models`.
    private static func filterSupported(
        _ models: [ModelInfo],
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        hardware: HardwareInfo?,
        mtpMode: MTPMode
    ) -> [ModelInfo] {
        let eligible = models.filter {
            !FlashNextLoadRefusal.blocks($0) && ModelRuntimeRequirements.isLocalEligible(
                modelID: $0.id, modelType: $0.modelType, hardware: hardware, available: runtimeCapabilities)
        }
        let ineligible = models.filter {
            FlashNextLoadRefusal.blocks($0) || !ModelRuntimeRequirements.isLocalEligible(
                modelID: $0.id, modelType: $0.modelType, hardware: hardware, available: runtimeCapabilities)
        }
        if !ineligible.isEmpty {
            let ids = ineligible.map(\.id).sorted().joined(separator: ", ")
            standaloneLogger.error(
                "Not serving permanently ineligible model(s): \(ids)")
        }
        // The managed Super owner is built only by the provider loop.
        let (supported, unsupported) = GLM5NextLocalQualification.partition(eligible.filter {
            !NemotronSuperServingPolicy.isServingIdentity(modelID: $0.id, modelType: $0.modelType)
        })
        let managedOnly = eligible.filter {
            NemotronSuperServingPolicy.isServingIdentity(modelID: $0.id, modelType: $0.modelType)
        }
        if !managedOnly.isEmpty {
            standaloneLogger.warning(
                "Not serving \(managedOnly.map(\.id).joined(separator: ", ")): it loads only in the provider daemon")
        }
        if !unsupported.isEmpty {
            let ids = unsupported.map(\.id).sorted().joined(separator: ", ")
            standaloneLogger.warning(
                "Not serving \(unsupported.count) model(s) without a CBv2 adapter (v0.7.5 serves everything through engine v2): \(ids)")
        }
        let (loadable, withoutMTP) = GLM5NextLocalServing.partition(supported, mode: mtpMode)
        if !withoutMTP.isEmpty {
            let ids = withoutMTP.map(\.id).sorted().joined(separator: ", ")
            standaloneLogger.warning(
                "Not serving GLM model(s) without native MTP (on by default; disabled by mtp_mode = \"off\" or DARKBLOOM_CBV2_MTP=0): \(ids)")
        }
        return loadable
    }

    /// Internal access so the +HTTP extension can pass the same
    /// default through to ``MultiModelBatchSchedulerEngine``.
    static let slotDefaultMaxTokens = SlotSizingSnapshot.defaultOutputTokens

    /// Update the advertised model list (e.g. after a rescan). Applies the
    /// same CBv2 supported-set filter as init. The serving set is part of
    /// the activation-reserve basis, so the update is:
    /// - SERIALIZED behind any in-flight load — that load passed its gate
    ///   against the current floor; raising it underneath would overcommit
    ///   the load transient (the update applies when the load finishes,
    ///   on either completion path);
    /// - PREFLIGHTED against the resident slots' serviceability floor — a
    ///   raise that would re-slice a resident grant below the minimum is
    ///   refused, exactly as the load path refuses such a newcomer;
    /// - and only then applied: list swapped, reserve pushed to the KV
    ///   budget actor, resident grants re-sliced — before a higher-floor
    ///   model can be exposed.
    /// Returns false only when refused (the current list stays); a deferred
    /// update returns true and may still be refused at apply time (logged).
    @discardableResult
    public func setModels(_ newModels: [ModelInfo]) async -> Bool {
        let filtered = Self.filterSupported(
            newModels, runtimeCapabilities: config.runtimeCapabilities, hardware: config.hardware, mtpMode: config.mtpMode)
        guard nativeMiMoReclaimAllowed else {
            pendingModelsUpdate = filtered
            return true
        }
        // `isLoadingAny` is the load gate itself (set before the load's
        // marker, held through install) AND the barrier `applyModels`
        // holds — so a concurrent setModels parks here too (last list wins).
        guard !isLoadingAny, modelsLoading.isEmpty else {
            pendingModelsUpdate = filtered
            standaloneLogger.info(
                "setModels deferred behind an in-flight load or update (\(self.modelsLoading.sorted()))")
            return true
        }
        let applied = await applyModels(filtered)
        // A setModels that overlapped THIS apply parked its list behind the
        // gate; drain it now (the load-completion paths drain too, but no
        // load may ever come).
        await applyDeferredModelsIfNeeded()
        return applied
    }

    /// Runs under the load gate (`isLoadingAny`), held from the preflight
    /// through the reserve push and the re-slice: the preflight suspends
    /// on each resident bridge, and a cold load entering meanwhile would
    /// pass its own gate under the OLD floor and install a slot the
    /// preflight never saw. Loads (and further updates) park on the gate
    /// exactly as they park behind a load. The push is epoch-stamped.
    private func applyModels(_ filtered: [ModelInfo]) async -> Bool {
        isLoadingAny = true
        defer {
            isLoadingAny = false
            releaseLoadGateWaiters()
        }
        let candidateReserve = UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: filtered.map(\.id) + Array(slots.keys) + Array(modelsLoading))
        guard await reserveKeepsSurvivorsServiceable(reserveBytes: candidateReserve) else {
            standaloneLogger.warning(
                "setModels refused: the new serving set's activation floor would re-slice a resident model's KV grant below the serviceability floor; keeping the current list")
            return false
        }
        guard nativeMiMoReclaimAllowed else {
            pendingModelsUpdate = filtered
            return true
        }
        self.models = filtered
        await pushActivationReserve()
        await resliceGrowSurvivors()
        return true
    }

    /// Stamp and push the live serving-set reserve into the KV budget actor.
    func pushActivationReserve() async {
        activationReserveEpoch += 1
        await kvBudget.setActivationReserveBytes(
            resolvedActivationReserveBytes, epoch: activationReserveEpoch)
    }

    /// Apply a `setModels` update deferred behind an in-flight load, once
    /// no load is in flight. Both completion paths of the load call this —
    /// the failure path too, where the restore-on-throw has just put the
    /// previous grants back and nothing else would re-size them.
    func applyDeferredModelsIfNeeded() async {
        guard let pending = pendingModelsUpdate, !isLoadingAny, modelsLoading.isEmpty
        else { return }
        pendingModelsUpdate = nil
        _ = await applyModels(pending)
        // A setModels that arrived while THIS apply held the gate parked
        // its list; apply it now rather than waiting for the next load.
        if pendingModelsUpdate != nil {
            await applyDeferredModelsIfNeeded()
        }
    }

    /// Start listening for HTTP connections. The server runs in a child task.
    public func start() throws {
        guard lifecycleState == .stopped else { return }
        try LocalBindPolicy.validateBind(host: config.host, authRequired: config.requiresAuth)
        try reopenNativeMiMoLifecycleForStart()

        responseTracker.setAccepting(true)
        lifecycleDraining = false
        didBind = false
        bindFailed = false
        let app = makeApplication()
        let serviceExitTail = nativeServiceExitTailForTesting
        serverTask = Task {
            do {
                try await app.runService(gracefulShutdownSignals: [])
            } catch is CancellationError {
                standaloneLogger.info("Standalone server cancelled")
            } catch {
                standaloneLogger.error("Standalone server failed to bind \(self.config.host):\(self.config.port): \(error.localizedDescription)")
                self.markBindFailed()
            }
            await serviceExitTail?()
        }
        kvSweepTask?.cancel()
        let sweepInterval = kvSweepInterval
        kvSweepTask = Task { [weak self, kvBudget] in
            while !Task.isCancelled {
                try? await taskSleep(sweepInterval)
                if Task.isCancelled { break }
                // Warmup first, so a session this tick starts stops the sweep at
                // its signal instead of relying on the queued sweep's recheck.
                await self?.retryShapeWarmups()
                kvBudget.proactiveReclaimSweep()
            }
        }
        memoryPressureMonitor?.cancel()
        let monitor = MemoryPressureMonitor(
            clearCache: { [memoryOnlyPool = kvBudget.memoryOnlyPool] in memoryOnlyPool.releaseAll(reason: .pressure) },
            writeMarker: { _ in }, emit: { _, _ in })
        monitor.start()
        memoryPressureMonitor = monitor
        lifecycleState = .running
        startMTPUpgradeMonitor()
    }

    /// Called by Hummingbird's onServerRunning once the socket is actually bound.
    func markBound() {
        didBind = true
        standaloneLogger.info("Standalone server listening on \(self.config.host):\(self.config.port)")
    }

    private func markBindFailed() {
        bindFailed = true
    }

    /// Wait until the server has confirmed it bound the port (true) or failed /
    /// timed out (false). Polls the actor flags set by onServerRunning / the
    /// server task — never an HTTP probe, so a foreign process holding the port
    /// can't produce a false positive.
    public func waitUntilBound(timeoutSeconds: Double = 5.0) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while ContinuousClock.now < deadline {
            if didBind { return true }
            if bindFailed || serverTask == nil { return false }
            try? await taskSleep( .milliseconds(50))
        }
        return didBind
    }

    /// Wait for the Hummingbird service task to exit. Local mode uses this as
    /// its serving lifetime so optional fan control ends only after the HTTP
    /// listener and every resident engine/cache resource have shut down.
    public func waitUntilStopped() async {
        while lifecycleState != .stopped || !nativeMiMoLoads.isEmpty {
            switch lifecycleState {
            case .running:
                _ = await serverTask?.value
                await stop()
            case .stopped:
                await stop()
            case .stopping:
                _ = await shutdownTask?.value
                if lifecycleState != .stopped {
                    // Pending/fault is not stopped. A real completion transition
                    // resumes these waiters; no timeout invents native release.
                    await withCheckedContinuation { nativeMiMoStopWaiters.append($0) }
                }
            }
        }
    }

    /// Stop the server and fully release resident serving resources. Concurrent
    /// callers and `waitUntilStopped()` join one teardown task.
    public func stop() async {
        lifecycleControlTask?.cancel()
        lifecycleControlTask = nil
        autoUpdateTask?.cancel()
        autoUpdateTask = nil
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        responseTracker.setAccepting(false)
        do { try closeNativeMiMoLifecycle() }
        catch {
            lifecycleState = .stopping
            lifecycleDraining = true
            standaloneLogger.error("Standalone native lifecycle close refused; ownership retained")
            return
        }
        switch lifecycleState {
        case .stopped:
            guard !nativeMiMoLoads.isEmpty else { return }
        case .stopping:
            if let task = shutdownTask { _ = await task.value; return }
            // A previous attempt remained pending. The native helper retries
            // only after actual owner/task/consumer progress, not mere elapsed time.
        case .running:
            break
        }

        let serviceTask = serverTask
        lifecycleState = .stopping
        let task = Task {
            await finishShutdown(serviceTask: serviceTask)
        }
        shutdownTask = task
        await task.value
    }

    /// Test helper retained for existing lifecycle tests.
    func stopAndWait() async {
        await stop()
    }

    func finishShutdown(serviceTask: Task<Void, Never>?) async {
        kvBudget.memoryOnlyPool.releaseAll(reason: .shutdown)
        memoryPressureMonitor?.cancel()
        memoryPressureMonitor = nil
        let originalServiceTask = stoppingServiceTask ?? serverTask ?? serviceTask
        stoppingServiceTask = originalServiceTask
        lifecycleControlTask?.cancel()
        lifecycleControlTask = nil
        let sweepTask = kvSweepTask
        sweepTask?.cancel()
        originalServiceTask?.cancel()
        let upgradeTask = mtpUpgradeMonitorTask
        upgradeTask?.cancel()

        // Drive native shutdown before joining request-dependent host tasks.
        // Unknown/incomplete native completion retains every actual handle.
        await retireAllNativeMiMoForStop()
        guard nativeMiMoLoads.isEmpty, !slots.keys.contains(where: isNativeMiMoSlot) else {
            lifecycleDraining = true
            lifecycleStatus.outcome = .draining
            lifecycleStatus.remaining = max(lifecycleStatus.remaining, max(1, nativeMiMoLoads.count))
            shutdownTask = nil
            return
        }
        nativeServiceJoinEnteredForTesting?()
        _ = await originalServiceTask?.value
        // Synchronous post-join observation, before any later actor/task await.
        // Nil outside explicit internal native tests; never supplies completion.
        nativeServiceJoinedForTesting?()
        await specDecFunnel.shutdown()
        await upgradeTask?.value
        mtpUpgradeMonitorTask = nil
        await sweepTask?.value
        kvSweepTask = nil

        // Retain only the bridges needed for their asynchronous drain. Keeping a
        // CachedSlot snapshot here would keep every model container alive until
        // after clearCache and leave its subsequently-freed buffers pooled.
        var residentBridges = slots.filter { !isNativeMiMoSlot($0.key) }.map { $0.value.bridge }
        for bridge in residentBridges {
            do { try await GLM5NextRetirement.beforeRelease(bridge) }
            catch {
                if let bundle = slots.values.first(where: { $0.bridge === bridge })?.bundle {
                    await GLM5NextRetirement.retainUnpublished(bundle, with: [self])
                } else {
                    GLM5NextLoadFaultState.retain([self, bridge])
                }
                lifecycleDraining = true
                lifecycleStatus.outcome = .draining
                lifecycleStatus.remaining = max(1, slots.count)
                shutdownTask = nil
                return
            }
        }
        residentBridges.removeAll()

        for key in Array(slots.keys) where !isNativeMiMoSlot(key) {
            await ModelContainerLoading.releaseExternalResources(in: slots[key]?.container)
            slots.removeValue(forKey: key)
            slotReservations.removeValue(forKey: key)
        }

        // Match ProviderLoop.unloadModel: drain first, then release every slot
        // and its model container, and only then clear MLX's allocator cache.
        guard nativeMiMoLoads.isEmpty, !slots.keys.contains(where: isNativeMiMoSlot),
              nativeMiMoReclaimAllowed else {
            lifecycleDraining = true
            lifecycleStatus.outcome = .draining
            lifecycleStatus.remaining = max(lifecycleStatus.remaining, max(1, nativeMiMoLoads.count))
            shutdownTask = nil
            return
        }
        if let clearMemoryCache = v2TestHooks?.clearMemoryCache {
            clearMemoryCache()
        } else {
            if nativeMiMoReclaimAllowed {
                MLX.Memory.clearCache()
                nativeMiMoTestHooks?.didClearCache?()
            }
        }
        serverTask = nil
        stoppingServiceTask = nil
        responseTracker.setAccepting(true)
        lifecycleDraining = false
        didBind = false
        bindFailed = false
        lifecycleState = .stopped
        shutdownTask = nil
        let stoppedWaiters = nativeMiMoStopWaiters
        nativeMiMoStopWaiters = []
        for waiter in stoppedWaiters { waiter.resume() }
    }

    // MARK: - Test/debug surface

    /// Synthetic native caller tests only. Holds/observes the REAL service
    /// Task; never replaces Hummingbird, its Task handle or a completion result.
    func setNativeServiceLifecycleHooksForTesting(
        exitTail: @escaping @Sendable () async -> Void,
        beforeJoin: @escaping @Sendable () -> Void,
        afterJoin: (@Sendable () -> Void)? = nil
    ) throws {
        guard nativeMiMoTestHooks != nil, lifecycleState == .stopped,
              serverTask == nil, stoppingServiceTask == nil else {
            throw MiMoV26NativeTransactionError.invalidLifecycle
        }
        nativeServiceExitTailForTesting = exitTail
        nativeServiceJoinEnteredForTesting = beforeJoin
        nativeServiceJoinedForTesting = afterJoin
    }

    func nativeServiceOwnershipForTesting() -> (stored: Bool, stopping: Bool) {
        (serverTask != nil, stoppingServiceTask != nil)
    }

    /// Bridge-level active request count for a resident model (admitted +
    /// engine-waiting), or nil when not resident. Live tests use this to
    /// observe stream lifecycle without reaching into the engine.
    func debugActiveRequestCount(modelId: String) async -> Int? {
        guard let slot = slots[modelId] else { return nil }
        return await slot.bridge.activeRequestCount()
    }

    func debugSlotReservationCount(modelId: String) -> Int {
        slotReservations[modelId] ?? 0
    }

    func debugOutstandingKVReservationBytes() async -> UInt64 {
        await kvBudget.outstandingReservedBytes()
    }

    /// Sweep signals the budget's reclaimer has received — wiring assertion
    /// seam for the periodic `kvSweepTask` (see `KVPoolReclaimer.sweepSignalCount`).
    func debugKVSweepSignalCount() async -> UInt64 {
        await kvBudget.reclaimerForTesting.sweepSignalCount
    }

    /// Lower the sweep cadence so a wiring test observes a signal without
    /// waiting out the production interval. Call before `start()`.
    func setKVSweepIntervalForTesting(_ interval: Duration) {
        kvSweepInterval = interval
    }

    func reservePendingLoadForTesting(requestID: String, bytes: UInt64) async -> Bool {
        guard requestID.hasPrefix("pending-load:"),
            let lease = await kvBudget.claimPendingLoad(
                requestID: requestID, weightBytes: bytes, minimumKVBytes: 0)
        else { return false }
        pendingLoadLeases[String(requestID.dropFirst("pending-load:".count))] = lease
        return true
    }

    /// The resident slot's engine KV grant in bytes (re-slice assertions).
    func debugEngineKVGrant(modelId: String) async -> Int? {
        guard let slot = slots[modelId] else { return nil }
        return await slot.bridge.engineKVBytesCapacity()
    }

    /// Install test hooks (scripted engine + deterministic memory).
    /// Test seam: swap the spec-dec funnel so lifecycle tests can gate the
    /// MTP preparation await deterministically.
    func setSpecDecFunnelForTesting(_ funnel: SpecDecArtifactFunnel) {
        specDecFunnel = funnel
    }

    func setV2TestHooksForTesting(_ hooks: V2TestHooks?) {
        v2TestHooks = hooks
    }

    #if DEBUG
        func setGLM5NextPostBuildProbeForTesting(
            _ probe: (@Sendable (EngineV2Bridge) async throws -> Bool)?
        ) {
            glm5NextPostBuildProbeForTesting = probe
        }
    #endif

    /// Load-funnel state an unproven GLM completion must keep (no refund).
    func glm5NextLoadRetentionForTesting(_ modelId: String) -> (pendingLease: Bool, loading: Bool, loadGateHeld: Bool) {
        (pendingLoadLeases[modelId] != nil, modelsLoading.contains(modelId), isLoadingAny)
    }

    func serviceBudgetIsIdleForTesting() -> Bool { kvBudget.serviceBudget.isIdle }

    /// Test seams for the `setModels`-during-load deferral: mark a load as
    /// in flight (the marker `ensureModelLoaded` sets before its gate), and
    /// finish it the way BOTH of its completion paths do — clear the marker,
    /// then apply the deferred update if one is pending.
    func markLoadInFlightForTesting(_ modelId: String) {
        isLoadingAny = true
        modelsLoading.insert(modelId)
    }

    func finishLoadForTesting(_ modelId: String) async {
        modelsLoading.remove(modelId)
        isLoadingAny = false
        releaseLoadGateWaiters()
        await applyDeferredModelsIfNeeded()
    }

    func hasDeferredModelsUpdateForTesting() -> Bool { pendingModelsUpdate != nil }

    /// Test seam: set a slot's last use, the eviction LRU signal.
    func setLastUsedAtForTesting(modelId: String, _ instant: ContinuousClock.Instant) {
        slots[modelId]?.lastUsedAt = instant
    }

    /// Test seam: whether a model still has a resident slot.
    func hasSlotForTesting(_ modelId: String) -> Bool {
        slots[modelId] != nil
    }

    // `awaitRegrowUnloadsForTesting` and `holdRegrowUnloadsForTesting` are the
    // shared regrow's (`EngineV2RegrowHost`).

    /// Test seams: this server's regrow kill switch (`[backend] regrow_idle_unload`).
    func setRegrowIdleUnloadForTesting(_ enabled: Bool) { regrowIdleUnloadEnabled = enabled }
    func regrowIdleUnloadForTesting() -> Bool { regrowIdleUnloadEnabled }

    /// Test seam: the last regrow's shortfall; nil when nothing fell short.
    func lastRegrowShortfallForTesting() -> Int? { lastRegrowShortfallBytes }

    #if DEBUG
    /// Test seam: a hold the regrow awaits at each `RegrowHoldPoint`; nil
    /// removes it.
    func setRegrowHoldForTesting(_ hold: (@Sendable (RegrowHoldPoint) async -> Void)?) {
        regrowHoldForTesting = hold
    }
    #endif

    /// Test seams: hold a slot reservation, as an accepted local request does,
    /// and release it.
    func reserveSlotForTesting(modelId: String) { slotReservations[modelId, default: 0] += 1 }
    func releaseSlotReservationForTesting(modelId: String) {
        let left = (slotReservations[modelId] ?? 0) - 1
        if left > 0 { slotReservations[modelId] = left } else { slotReservations.removeValue(forKey: modelId) }
    }

    #if DEBUG
    /// Test seams: hold `bytes` of transient MTP staging against a target no
    /// slot owns, and release it.
    func retainMTPStagingForTesting(bytes: UInt64) -> UUID {
        mtpStagingReservations.retainPreparingTarget(ObjectIdentifier(regrowStagingTestTarget), bytes: bytes)
    }
    func releaseMTPStagingForTesting(_ id: UUID) { mtpStagingReservations.releasePreparingTarget(id) }
    #endif

    /// Install a fully-formed slot, bypassing the load path (unit tests).
    func installSlotForTesting(
        modelId: String,
        bridge: EngineV2Bridge,
        container: MLXLMCommon.ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        modelType: String? = nil,
        isVLM: Bool = false
    ) {
        slots[modelId] = CachedSlot(
            bridge: bridge,
            container: container,
            tokenizer: tokenizer,
            modelType: modelType,
            isVLM: isVLM,
            sizing: sizing,
            lastUsedAt: .now
        )
    }

    /// Drive the real load-time re-slice + bridge build (unit tests: real
    /// orchestration, scripted engine via `setV2TestHooksForTesting`).
    func buildSlotForTesting(
        modelId: String,
        modelType: String?,
        container: MLXLMCommon.ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        isVLM: Bool = false,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil
    ) async throws -> EngineV2Bridge {
        // Convenience shape: box the container the way loadModel does (the
        // caller also holds its own reference, so unwind-ordering assertions
        // use the box variant below instead).
        let newcomer = EngineV2NewcomerBox(container)
        let bridge = try await resliceAndBuildSlot(
            modelId: modelId,
            modelType: modelType,
            isVLM: isVLM,
            modelDirectory: nil,
            newcomer: newcomer,
            tokenizer: tokenizer,
            sizing: sizing,
            modelArtifactSHA256: modelArtifactSHA256,
            cacheEligibleWeightHash: cacheEligibleWeightHash)
        guard let installContainer = newcomer.container else {
            throw StandaloneServerError.capacityUnavailable(
                "internal: newcomer container missing at install for '\(modelId)'")
        }
        slots[modelId] = CachedSlot(
            bridge: bridge,
            container: installContainer,
            tokenizer: tokenizer,
            modelType: modelType,
            isVLM: isVLM,
            sizing: sizing,
            lastUsedAt: .now,
            modelArtifactSHA256: modelArtifactSHA256,
            cacheEligibleWeightHash: cacheEligibleWeightHash)
        return bridge
    }

    /// Box variant: the caller hands over container OWNERSHIP, so the
    /// unwind-ordering regression test can observe (via a weak reference)
    /// that a failed build releases the newcomer's weights BEFORE survivor
    /// grants are restored.
    func resliceAndBuildSlotForTesting(
        modelId: String,
        modelType: String?,
        isVLM: Bool = false,
        modelDirectory: URL? = nil,
        newcomer: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil
    ) async throws -> EngineV2Bridge {
        try await resliceAndBuildSlot(
            modelId: modelId,
            modelType: modelType,
            isVLM: isVLM,
            modelDirectory: modelDirectory,
            newcomer: newcomer,
            tokenizer: tokenizer,
            sizing: sizing,
            modelArtifactSHA256: modelArtifactSHA256,
            cacheEligibleWeightHash: cacheEligibleWeightHash)
    }

    /// MTP-aware variant of the standalone re-slice seam. It drives the same
    /// assistant load, floor fallback, sizing, and engine construction as a
    /// real local load without publishing the resulting slot.
    func resliceAndBuildMTPBundleForTesting(
        modelId: String,
        modelType: String?,
        newcomer: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        specDecPreparation: SpecDecPreparation
    ) async throws -> (bundle: ProviderEngineBundle, sizing: SlotSizingSnapshot) {
        let build = try await resliceAndBuildBundle(
            modelId: modelId,
            modelType: modelType,
            isVLM: false,
            modelDirectory: nil,
            newcomer: newcomer,
            tokenizer: tokenizer,
            targetSizing: sizing,
            specDecPreparation: specDecPreparation)
        return (build.bundle, build.sizing)
    }

    /// Test seam: the post-bridge-guard failure unwind (retire bridge →
    /// release newcomer weights → regrow survivors, in that order).
    func unwindBuiltSlotAndRegrowForTesting(
        bridge: EngineV2Bridge, newcomer: EngineV2NewcomerBox
    ) async throws {
        try await unwindBuiltSlotAndRegrow(bridge: bridge, newcomer: newcomer)
    }

    /// Drive one LRU idle-eviction pass (unit tests).
    func evictLRUIdleSlotForTesting() async -> Bool {
        let acquired = !isLoadingAny
        if acquired { isLoadingAny = true }
        defer {
            if acquired { isLoadingAny = false; releaseLoadGateWaiters() }
        }
        return await evictLRUIdleSlot()
    }

    /// Returns the port the server is configured on.
    public var port: UInt16 {
        config.port
    }

    // MARK: - Model lifecycle (LRU + memory headroom + reservation)

    /// Effective concurrent-request cap for a v2 engine slot: the
    /// per-model override when configured, else the box-wide value,
    /// clamped to [1, 8] — same policy as `ProviderLoop`.
    func engineV2MaxConcurrent(forModel modelId: String) -> Int {
        let raw = config.engineV2MaxConcurrentByModel[modelId]
            ?? config.engineV2MaxConcurrent
        return ServingPerformanceProfiles.requestedConcurrency(raw)
    }

    /// Fleet KV budget for a prospective residency set: the unified-memory
    /// cap minus Σ resident weights (all slots + the newcomer's + memory
    /// charged to retained GLM owners outside any slot), with no
    /// operator reserve (standalone mode has none — the cap-implied reserve
    /// is what holds memory back, exactly as in `availableMemoryGb`).
    /// `activationReserveBytes` overrides the live serving-set reserve for a
    /// PROSPECTIVE set (a `setModels` preflight); nil reads live. A set with
    /// GLM-5.3-Flash (`extraModelType` names the newcomer's family) is also
    /// held to the GPU limit (`GLM5NextGPULimitKVBudget`).
    func fleetKVBudgetBytes(
        extraWeightBytes: Int, extraModelType: String? = nil, activationReserveBytes: UInt64? = nil,
        excludingModelIDs: Set<String> = [], excludingTransientReservations: Bool = false,
        heldToGPULimit: Bool = true
    ) -> UInt64 {
        var totalWeights = MTPStagingReservations.adding(
            UInt64(max(0, extraWeightBytes)), excludingTransientReservations ? 0 : mtpStagingBytes)
        for (id, slot) in slots where !excludingModelIDs.contains(id) {
            let (sum, overflow) = totalWeights
                .addingReportingOverflow(UInt64(max(0, slot.sizing.weightsBytes)))
            totalWeights = overflow ? .max : sum
        }
        let physical = v2TestHooks?.physicalMemoryBytes
            ?? ProcessInfo.processInfo.physicalMemory
        let retainedGLM = v2TestHooks?.retainedResidentBytes ?? GLM5NextLoadFaultState.retainedResidentBytes
        let resident = GLM5NextLoadFaultState.saturatingSum([totalWeights, retainedGLM])
        let reserve = activationReserveBytes ?? resolvedActivationReserveBytes
        let budget = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: physical,
            residentWeightBytes: resident,
            activationReserveBytes: reserve,
            configReserveBytes: 0)
        return GLM5NextGPULimitKVBudget.budgetBytes(
            budget, modelTypes: slots.filter { !excludingModelIDs.contains($0.key) }.map(\.value.modelType)
                + [extraModelType],
            retainedGLMBytes: retainedGLM, residentWeightBytes: resident,
            activationReserveBytes: reserve,
            limit: v2TestHooks?.gpuLimit ?? (v2TestHooks?.physicalMemoryBytes == nil ? .live() : .unread),
            enabled: heldToGPULimit && GLM5NextGPULimitKVBudget.enabled())
    }

    /// True iff every resident slot's re-sliced grant under `reserveBytes`
    /// clears the serviceability floor — the check the load path applies to
    /// a newcomer, applied to a serving-set change that raises the floor
    /// with no newcomer at all (mirrors the provider's advertise preflight).
    func reserveKeepsSurvivorsServiceable(reserveBytes: UInt64) async -> Bool {
        let survivors = await existingSlotGrants(excludingModelId: "")
        guard !survivors.isEmpty else { return true }
        let targets = EngineV2KVSizing.resliceGrants(
            existing: survivors.map(\.slot),
            newcomer: nil,
            fleetKVBudgetBytes: fleetKVBudgetBytes(
                extraWeightBytes: 0, activationReserveBytes: reserveBytes),
            minimumGrantBytes: Self.minimumGrantBytes(survivors))
        return Self.resliceKeepsSlotsServiceable(targets, existing: survivors)
    }

    /// The activation reserve for the standalone serving set — configured
    /// models ∪ resident slots ∪ in-flight loads (measured per-model floors,
    /// env raise-only above them), the figure every gate below carves: the
    /// load gate, the KV budget, engine grants, and the post-load probes.
    /// Static in practice (only configured models load), so it matches the
    /// value the KV budget actor was initialized with.
    var resolvedActivationReserveBytes: UInt64 {
        UnifiedMemoryCap.resolvedActivationReserveBytes(
            modelIDs: models.map(\.id) + Array(slots.keys) + Array(modelsLoading))
    }

    /// Measured live KV headroom for the post-load guards in
    /// `ensureModelLoaded`, read through `kvBudget` like its load admission.
    var postLoadKVHeadroomBytes: UInt64 {
        KVHeadroomProbe.measuredLiveKVHeadroomBytes(
            budget: kvBudget, activationReserveBytes: resolvedActivationReserveBytes)
    }

    /// One existing slot's re-slice bookkeeping (mirrors the ProviderLoop's
    /// `ExistingSlotGrant`): sizing inputs, the grant BEFORE this re-slice
    /// (the restore point), and the bridge whose ceiling gets updated.
    struct ExistingSlotGrant: Sendable {
        let slot: EngineV2KVSizing.ResliceSlot
        let previousGrant: Int
        let minimumGrantBytes: Int
        let bridge: EngineV2Bridge
    }

    /// Shared by native/ordinary loads and serving-set reserve raises. A local
    /// model must retain the same workspace floor as a network provider.
    nonisolated static func resliceKeepsSlotsServiceable(
        _ targets: [String: Int], existing: [ExistingSlotGrant]
    ) -> Bool {
        EngineV2KVSizing.resliceMeetsServiceabilityFloor(
            targets, minimumGrantBytes: minimumGrantBytes(existing))
    }

    /// Every slot's serviceability floor by model, for `resliceGrants` and
    /// `resliceKeepsSlotsServiceable`.
    nonisolated static func minimumGrantBytes(_ existing: [ExistingSlotGrant]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: existing.map { ($0.slot.modelId, $0.minimumGrantBytes) })
    }

    private struct SlotBuild {
        let bundle: ProviderEngineBundle
        let sizing: SlotSizingSnapshot
    }

    func existingSlotGrants(excludingModelId: String) async -> [ExistingSlotGrant] {
        var existing: [ExistingSlotGrant] = []
        for (modelId, slot) in slots
        where modelId != excludingModelId && !evictingModels.contains(modelId) {
            // Exact logical admission target for rollback.
            // A paged slot's larger immutable physical claim is tracked by
            // slotKVBytesClaim(), but must not replace a previously-shrunk
            // logical restore point.
            let currentGrant = await slot.bridge.resliceAdmissionBytesClaim()
            existing.append(
                ExistingSlotGrant(
                    slot: EngineV2KVSizing.ResliceSlot(
                        modelId: modelId,
                        fp16KVBytesPerToken: slot.sizing.fp16KVBytesPerToken,
                        maxContextLength: slot.sizing.maxContextLength),
                    previousGrant: currentGrant,
                    minimumGrantBytes: await slot.bridge.minimumServiceableGrantBytes(),
                    bridge: slot.bridge))
        }
        return existing
    }

    /// Re-slice KV grants for the newcomer + existing slots, shrink existing
    /// engines, and build the newcomer's bridge — the same shrink-first /
    /// restore-on-throw / grow-after sequence as
    /// `ProviderLoop.resliceAndBuildEngineV2Slot`, over the shared pure
    /// policy (`EngineV2KVSizing.resliceGrants`). Unwind ordering MIRRORS the
    /// loop (Codex review): on a construction throw the failed newcomer's
    /// weights are dropped through the `EngineV2NewcomerBox` (release →
    /// `clearCache`) BEFORE survivor grants are restored. Even locally this
    /// matters — a request for an already-loaded model can re-enter the
    /// actor while this load holds `isLoadingAny`, and a survivor whose grant
    /// was restored while the failed weights were still resident would accept
    /// work against capacity that assumes those weights are already gone.
    /// Runs inside the `isLoadingAny` critical section (the standalone
    /// re-slice serialization). Returns the built bridge; the caller installs
    /// the `CachedSlot` only after its post-bridge headroom guard passes.
    private func resliceAndBuildSlot(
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
        let build = try await resliceAndBuildBundle(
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

    private func resliceAndBuildBundle(
        modelId: String,
        modelType: String?,
        isVLM: Bool,
        modelDirectory: URL?,
        newcomer newcomerBox: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        targetSizing: SlotSizingSnapshot,
        specDecPreparation: SpecDecPreparation,
        modelArtifactSHA256: String? = nil,
        cacheEligibleWeightHash: String? = nil
    ) async throws -> SlotBuild {
        if case .nativeMiMo? = newcomerBox.modelContainer {
            // Native setup has its own retained transaction path. Never enter
            // this legacy release/clear/restore-on-throw implementation.
            throw MiMoV26NativeTransactionError.warmRebuildUnsupported
        }
        try requireNativeMiMoNewWorkAllowed()
        var prepared: EngineV2ServingPreparation
        do {
            prepared = try await EngineV2SlotFactory.prepareProductionModel(
                modelId: modelId,
                isVLM: isVLM,
                modelDirectory: modelDirectory,
                container: newcomerBox.borrowModel(),
                specDecPreparation: specDecPreparation,
                maximumContextLength: targetSizing.maxContextLength,
                assistantLoader: v2TestHooks?.assistantLoader
                    ?? ProductionProviderMTPAssistantLoader(),
                emitTelemetry: v2TestHooks?.emitTelemetry,
                logInfo: { standaloneLogger.info("\($0)") },
                logWarning: { standaloneLogger.warning("\($0)") })
        } catch {
            let failure = await GLM5NextRetirement.validatedFailure(error, retaining: [newcomerBox],
                charging: newcomerBox, residentBytes: GLM5NextLoadFaultState.residentBytes(targetSizing.weightsBytes))
            if GLM5NextLoadFunnel.isUnproven(failure) { throw failure }
            await newcomerBox.releaseAfterExternalResources()
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            throw failure
        }
        try requireNativeMiMoNewWorkAllowed()
        // Prepare-stage fail-open: the drafter never became resident, so drop
        // its share of the pending-load reservation now instead of holding
        // phantom bytes through the re-slice and engine build (mirrors
        // ProviderLoop.resliceAndBuildEngineV2Bundle).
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
        var fleetBudget = fleetKVBudgetBytes(extraWeightBytes: sizing.weightsBytes, extraModelType: modelType)
        var targets = EngineV2KVSizing.resliceGrants(
            existing: existing.map(\.slot),
            newcomer: newcomer,
            fleetKVBudgetBytes: fleetBudget,
            minimumGrantBytes: minimumGrants)

        // Serviceability floor (fail loud): refuse a load that would leave
        // any slot below the minimum serveable live-KV grant.
        if !Self.resliceKeepsSlotsServiceable(targets, existing: existing), prepared.assistant != nil,
            !prepared.requiresGLM5NextNativeMTP
        {
            standaloneLogger.warning(
                "mtp: model=\(modelId) fallback reason=\(MTPFallbackReason.assistantResliceFloor.rawValue); retrying target-only before refusing the load")
            prepared.assistant?.release()
            prepared = try prepared.fallingBack(.assistantResliceFloor)
            sizing = targetSizing.replacingAuxiliaryWeightBytes(0)
            if let pendingLoad = pendingLoadLeases[modelId] {
                await kvBudget.reducePendingLoad(pendingLoad, remainingWeightBytes: 0)
            }
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            fleetBudget = fleetKVBudgetBytes(extraWeightBytes: sizing.weightsBytes, extraModelType: modelType)
            targets = EngineV2KVSizing.resliceGrants(
                existing: existing.map(\.slot),
                newcomer: newcomer,
                fleetKVBudgetBytes: fleetBudget,
                minimumGrantBytes: minimumGrants)
        }
        kvBudget.memoryOnlyPool.updateBudget(fleetKVHeadroomBytes: fleetBudget)
        guard Self.resliceKeepsSlotsServiceable(targets, existing: existing)
        else {
            let floorGb = String(
                format: "%.1f",
                Double(EngineV2KVSizing.minimumServiceableGrantBytes) / (1024 * 1024 * 1024))
            EngineV2Factory.emitRefusalTelemetry(
                modelId: modelId,
                reason: .resliceFloor,
                error: nil,
                emitTelemetry: v2TestHooks?.emitTelemetry)
            // Pre-shrink refusal: no grants were mutated, but drop the
            // newcomer's weights promptly (mirrors ProviderLoop) so live
            // residency reflects the refusal before the caller's error
            // handling runs.
            prepared.assistant?.release()
            await newcomerBox.releaseAfterExternalResources()
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            throw StandaloneServerError.capacityUnavailable(
                "loading '\(modelId)' would leave a model without its fixed request "
                    + "workspace, admission watermark and \(floorGb) GB minimum KV allowance "
                    + "(fleet KV budget \(fleetBudget) B across \(existing.count + 1) slots) — refused")
        }

        // The newcomer's grant for the same set without the GPU-limit hold: the reference for its GLM rows
        // (`EngineV2Factory.prepareProductionBackend`).
        let rowsReference = GLM5NextPromptPolicy.applies(modelType: modelType)
            ? EngineV2KVSizing.resliceGrants(
                existing: existing.map(\.slot), newcomer: newcomer,
                fleetKVBudgetBytes: fleetKVBudgetBytes(
                    extraWeightBytes: sizing.weightsBytes, extraModelType: modelType, heldToGPULimit: false),
                minimumGrantBytes: minimumGrants)[modelId]
            : nil

        // Phase 1 — SHRINKS first, so Σ(ceilings) never exceeds the fleet
        // budget at any instant.
        for entry in existing {
            try requireNativeMiMoNewWorkAllowed()
            if let target = targets[entry.slot.modelId], target < entry.previousGrant {
                await entry.bridge.updateKVBytesCapacity(target)
            }
        }

        // Phase 2 — build the newcomer with its grant. Restore-on-throw:
        // grow every shrunk engine back to its exact previous grant.
        // `newcomer.borrow()` is evaluated inline (covered by the outer
        // `try`) so the container reference lives only for the duration of
        // the build call — by the time the catch runs, the box holds the
        // last strong reference and `release()` frees the weights.
        let bundle: ProviderEngineBundle
        do {
            try requireNativeMiMoNewWorkAllowed()
            v2TestHooks?.onModelArtifactSHA256?(modelArtifactSHA256)
            v2TestHooks?.onCacheEligibleWeightHash?(cacheEligibleWeightHash)
            v2TestHooks?.onGLMRowsReference?(modelId, rowsReference)
            bundle = try await EngineV2SlotFactory.makeProductionBundle(
                modelId: modelId,
                modelType: modelType,
                isVLM: isVLM,
                modelDirectory: modelDirectory,
                container: newcomerBox.borrowModel(),
                tokenizer: tokenizer,
                sizing: sizing,
                kvBytesCapacity: targets[modelId] ?? 0,
                glm5NextRowsReferenceBytes: rowsReference,
                maxConcurrentRequests: engineV2MaxConcurrent(forModel: modelId),
                automaticallySelectConcurrency: !config.engineV2MaxConcurrentIsExplicit
                    && config.engineV2MaxConcurrentByModel[modelId] == nil,
                kvBudget: kvBudget,
                // Paged capacity decision carves the same serving-set reserve
                // as the grants above (was the flat default).
                activationReserveBytes: resolvedActivationReserveBytes,
                kvBackendConfig: config.engineV2KVBackend,
                kvBackendConfigByModel: config.engineV2KVBackendByModel,
                kvQuantizationConfig: config.engineV2KVQuantization,
                kvQuantizationConfigByModel: config.engineV2KVQuantizationByModel,
                checkpointQuantizationConfig: config.engineV2KVCheckpointQuantization,
                checkpointQuantizationConfigByModel: config.engineV2KVCheckpointQuantizationByModel,
                mtpAcceptanceConfig: config.mtpAcceptance,
                mtpAcceptanceConfigByModel: config.mtpAcceptanceByModel,
                prefillDeadlineMode: config.prefillDeadlineMode,
                modelArtifactSHA256: modelArtifactSHA256,
                weightHash: cacheEligibleWeightHash,
                specDecPreparation: specDecPreparation,
                preparedModel: prepared,
                emitTelemetry: v2TestHooks?.emitTelemetry,
                makeEngineOverride: v2TestHooks?.makeEngine,
                logInfo: { standaloneLogger.info("\($0)") },
                logWarning: { standaloneLogger.warning("\($0)") })
        } catch {
            // Restore-on-throw in the Codex-review order: (1) release the
            // newcomer's weights, (2) clearCache so the pool returns their
            // buffers, (3) restore every shrunk engine to its previous grant.
            // Restoring before the weights are gone would let Σ(grants)
            // exceed the true fleet budget while the failed container was
            // still resident.
            var owners: [AnyObject] = [newcomerBox]
            if let assistant = prepared.assistant { owners.append(assistant) }
            // Unproven: survivors stay shrunk; the newcomer's weights and grant stay charged.
            let failure = await GLM5NextRetirement.validatedFailure(error, retaining: owners,
                charging: newcomerBox,
                residentBytes: GLM5NextLoadFaultState.residentBytes(sizing.weightsBytes, targets[modelId] ?? 0))
            if GLM5NextLoadFunnel.isUnproven(failure) { throw failure }
            prepared.assistant?.release()
            await newcomerBox.releaseAfterExternalResources()
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            for entry in existing {
                guard nativeMiMoReclaimAllowed else { break }
                await entry.bridge.updateKVBytesCapacity(entry.previousGrant)
            }
            throw failure
        }

        // Phase 3 — grow-side targets (self-healing when a previous state
        // left a slot under-granted).
        for entry in existing {
            guard nativeMiMoReclaimAllowed else { break }
            if let target = targets[entry.slot.modelId], target > entry.previousGrant {
                await entry.bridge.updateKVBytesCapacity(target)
            }
        }

        if bundle.bridge.isGLM5NextManaged {
            await bundle.bridge.installGLMSoloGrant { [weak self] in await self?.glmSoloGrant(for: modelId) }
        }
        return SlotBuild(bundle: bundle, sizing: sizing)
    }

    private func glmSoloGrant(for id: String) -> UInt64? {
        let peers = Set(slots.keys).union(modelsLoading).union(evictingModels).subtracting([id])
        guard slots[id] != nil, !peers.isEmpty else { return nil }
        return fleetKVBudgetBytes(extraWeightBytes: 0, excludingModelIDs: peers)
    }

    /// Post-bridge-guard failure unwind (mirrors
    /// `ProviderLoop.unwindBuiltSlotAndRegrow`): retire the built bridge,
    /// RELEASE the aborted newcomer's weights, and only then regrow the
    /// survivors — in that order, so the regrow's fleet budget reflects true
    /// residency and Σ(grants) never exceeds it. Caller holds `isLoadingAny`.
    /// An unproven GLM retirement retains the bundle and newcomer and THROWS:
    /// no weight release, cache clear or regrowth may follow it.
    private func unwindBuiltSlotAndRegrow(
        bundle: ProviderEngineBundle, newcomer: EngineV2NewcomerBox
    ) async throws {
        do { try await GLM5NextRetirement.beforeRelease(bundle.bridge) }
        catch {
            GLM5NextLoadFaultState.retain([bundle, newcomer])
            throw GLM5NextManagedLoadError.retirementUnproven
        }
        bundle.releaseAssistant()
        await newcomer.releaseAfterExternalResources()
        if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
        await resliceGrowSurvivors()
    }

    private func unwindBuiltSlotAndRegrow(
        bridge: EngineV2Bridge, newcomer: EngineV2NewcomerBox
    ) async throws {
        try await unwindBuiltSlotAndRegrow(
            bundle: ProviderEngineBundle(targetOnly: bridge), newcomer: newcomer)
    }

    /// Grow the surviving slots back to their re-sliced shares after an
    /// eviction (a lone survivor gets the FULL fleet budget back). Called
    /// from the eviction path, i.e. inside `isLoadingAny`. The decision is
    /// the shared regrow's (`EngineV2RegrowHost.runEngineV2Regrow`, one owner
    /// for this server and `ProviderLoop`); this server supplies its reads
    /// and its eviction (the conformance below). The floors keep a slot a
    /// load funded to its floor from being shrunk back below it.
    func resliceGrowSurvivors() async {
        await runEngineV2Regrow()
    }

    /// A model a regrow is unloading takes no new request: `acquireModel`
    /// checks first, and again with no await before its reservation.
    func throwIfRegrowUnloading(_ modelId: String) throws {
        guard regrowPendingUnload.contains(modelId) else { return }
        throw MultiModelBatchSchedulerEngineError.requestRejected(EngineV2KVSizing.regrowUnloadingRefusal)
    }

    private static func isRetainedGLM5Next(_ bridge: EngineV2Bridge) -> Bool {
        bridge.isGLM5NextManaged && GLM5NextLoadFaultState.isRetained
    }

    /// Evicts the least recently used slot with no request, reservation or load on it; with `usedBefore`, only one
    /// last used before then (the idle unload, `StandaloneServer+IdleUnload`).
    func evictLRUIdleSlot(usedBefore cutoff: ContinuousClock.Instant? = nil) async -> Bool {
        guard nativeMiMoReclaimAllowed else { return false }
        // An idle warm-up or calibration is a request of the model it runs on,
        // so for a moment that model looks busy. A load ends it, as a request does.
        var foreground: IdleCalibrationForegroundLease?
        defer { foreground?.finish() }
        if cutoff == nil, kvBudget.serviceBudget.idleCalibration.hasSession,
            case .admitted(let lease) = await kvBudget.serviceBudget.idleCalibration.admitForeground()
        {
            foreground = lease
        }
        // The base implementation retained complete CachedSlot copies in
        // both this snapshot and the selected local. Those copies could keep
        // the container alive across allocator purge and survivor regrowth.
        // Bridge shutdown explicitly drops its engine; retain only that
        // identity and scalar LRU metadata, never the container itself.
        let snapshot = slots.map {
            (key: $0.key, bridge: $0.value.bridge, lastUsedAt: $0.value.lastUsedAt)
        }
        var selected: (key: String, bridge: EngineV2Bridge, lastUsedAt: ContinuousClock.Instant)?

        for entry in snapshot {
            // A retained GLM slot can never release its memory, so selecting it
            // would block every eviction another load needs.
            guard !Self.isRetainedGLM5Next(entry.bridge),
                  cutoff.map({ entry.lastUsedAt < $0 }) ?? true,
                  slots[entry.key]?.bridge === entry.bridge,
                  !evictingModels.contains(entry.key),
                  !isMTPUpgradeTargetRetained(entry.key),
                  (slotReservations[entry.key] ?? 0) == 0 else { continue }

            let active = await entry.bridge.activeRequestCount()
            guard slots[entry.key]?.bridge === entry.bridge,
                  !evictingModels.contains(entry.key),
                  !isMTPUpgradeTargetRetained(entry.key),
                  (slotReservations[entry.key] ?? 0) == 0,
                  active == 0 else { continue }

            if let afterProbe = v2TestHooks?.afterEvictionActivityProbe {
                await afterProbe(entry.key)
                guard slots[entry.key]?.bridge === entry.bridge,
                      !evictingModels.contains(entry.key),
                      !isMTPUpgradeTargetRetained(entry.key),
                      (slotReservations[entry.key] ?? 0) == 0 else { continue }
            }

            if selected == nil || entry.lastUsedAt < selected!.lastUsedAt {
                selected = entry
            }
        }

        guard let selected, !Self.isRetainedGLM5Next(selected.bridge),
              slots[selected.key]?.bridge === selected.bridge,
              !evictingModels.contains(selected.key),
              !isMTPUpgradeTargetRetained(selected.key),
              (slotReservations[selected.key] ?? 0) == 0 else {
            return false
        }
        return await evictSlot(selected.key, bridge: selected.bridge, usedBefore: cutoff)
    }

    /// Evicts `evictKey` if it still holds `bridge` with no request,
    /// reservation, eviction or MTP upgrade on it. The caller holds the load
    /// gate. Shared by the LRU eviction and a regrow's idle victim.
    func evictSlot(_ evictKey: String, bridge: EngineV2Bridge, usedBefore cutoff: ContinuousClock.Instant?) async -> Bool {
        let isQwen4 = Qwen4SupportPolicy.isQwen4ModelType(slots[evictKey]?.modelType)

        let active = await bridge.activeRequestCount()
        guard !Self.isRetainedGLM5Next(bridge), slots[evictKey]?.bridge === bridge,
              !evictingModels.contains(evictKey),
              !isMTPUpgradeTargetRetained(evictKey),
              (slotReservations[evictKey] ?? 0) == 0,
              cutoff.map({ (slots[evictKey]?.lastUsedAt ?? .now) < $0 }) ?? true,
              active == 0 else {
            return false
        }

        if isNativeMiMoSlot(evictKey) {
            guard let state = nativeMiMoLoads[evictKey] else { return false }
            let token = UUID()
            state.evictionReclaimToken = token
            await retireNativeMiMoIfReady(modelID: evictKey, expectedLoad: state.load, afterActualProgress: true)
            if state.evictionReclaimToken == token { state.evictionReclaimToken = nil }
            guard nativeMiMoLoads[evictKey] == nil, slots[evictKey] == nil else { return false }
            guard lifecycleState != .stopping, !lifecycleDraining, nativeMiMoReclaimAllowed else { return true }
            // The typed retirement and helper-frame alias drop already happened.
            // This caller owns the existing common load gate; do not self-wait it.
            MLX.Memory.clearCache()
            nativeMiMoTestHooks?.didClearCache?()
            await pushActivationReserve()
            if nativeMiMoReclaimAllowed,
                KVHeadroomProbe.hasServeableKVHeadroom(activationReserveBytes: resolvedActivationReserveBytes) {
                await resliceGrowSurvivors()
            }
            return true
        }
        guard nativeMiMoReclaimAllowed,
              let bundle = slots[evictKey]?.bundle, bundle.bridge === bridge else { return false }
        evictingModels.insert(evictKey)
        defer { evictingModels.remove(evictKey) }
        let deviceActivity = kvBudget.serviceBudget.beginUnboundedActivity()
        var retainActivity = false
        defer { if !retainActivity { deviceActivity.finish() } }
        // Drain the v2 bridge (running requests finish, new submissions are
        // rejected by the engine), then release the container reference.
        do { try await GLM5NextRetirement.beforeRelease(bridge) }
        catch {
            retainActivity = true
            await GLM5NextRetirement.retainUnpublished(bundle, with: [self, deviceActivity])
            return false
        }
        guard slots[evictKey]?.bridge === bridge else { return false }
        bundle.releaseAssistant()
        await ModelContainerLoading.releaseExternalResources(in: slots[evictKey]?.container)
        guard slots[evictKey]?.bridge === bridge else { return false }
        slots.removeValue(forKey: evictKey)
        // Mandatory: freed weights linger in MLX's pool (GPU.cacheMemory), which
        // availableMemoryGb / GlobalKVCacheBudget now count as used — without this
        // the next load's gate and the surviving model's KV budget don't see the
        // freed memory. Mirrors ProviderLoop.unloadModel.
        if let clearMemoryCache = v2TestHooks?.clearMemoryCache {
            clearMemoryCache()
        } else {
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
        }
        if isQwen4 { qwen4MemoryRetirement = NativeMemoryRetirementWindow() }
        loadMemoryRetirement = NativeMemoryRetirementWindow()
        // The evicted slot may have been the last carrier of a higher floor
        // (a model `setModels` already removed from the list): the live
        // reserve relaxes with it, and the KV budget actor must follow
        // BEFORE the survivors grow into the difference — or the global
        // gate keeps rejecting requests the enlarged grants admit.
        await pushActivationReserve()
        // Re-slice GROW the survivors: with this model's weights gone the
        // fleet KV budget rises, and the remaining engines take their new
        // fair shares (a lone survivor gets the FULL budget back).
        await resliceGrowSurvivors()
        standaloneLogger.info("Evicted LRU model: \(evictKey)")
        return true
    }

    func evictIfNeededForLoad(allowEviction: Bool = true) async throws {
        guard slots.count >= config.maxCachedModels else { return }

        guard allowEviction, await evictLRUIdleSlot() else {
            throw StandaloneServerError.capacityUnavailable(
                "All \(config.maxCachedModels) cached model slot(s) are active; try again when a request finishes"
            )
        }
    }

    func ensureMemoryHeadroomForLoad(
        requiredGb: Double, waitForQwen4Retirement: Bool = false,
        allowEviction: Bool = true
    ) async throws {
        guard requiredGb.isFinite, requiredGb > 0 else { return }

        // Busy engines keep the MLX buffer pool (idle-gated sweep) and their
        // retained free KV segments, so drop both once before evicting a
        // cached model for room.
        var poolDropped = !GlobalKVCacheBudget.busyEnginesKeepReclaimableMemory()
        var tierReleased = false
        while await availableMemoryGb(checkingNow: loadMemoryRetirement?.nextDelay() != nil) < requiredGb {
            try Task.checkCancellation()
            if waitForQwen4Retirement, let retirement = qwen4MemoryRetirement,
                try await retirement.pauseForRecheck() { continue }
            if let retirement = loadMemoryRetirement,
                try await retirement.pauseForRecheck() { continue }
            if !poolDropped {
                poolDropped = true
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
            guard allowEviction, await evictLRUIdleSlot() else {
                throw StandaloneServerError.capacityUnavailable(
                    String(format: "Insufficient memory headroom to load model (needs %.1f GB available)", requiredGb)
                )
            }
        }
    }

    /// Drops what a load reclaims without evicting: the RAM-only prefix tier,
    /// retained free KV segments (engines drop them at their next step; this
    /// waits briefly), then MLX's buffer cache, which device-filled segments
    /// return to.
    func releaseReclaimableMemoryForLoad() async {
        let releases = kvBudget.memoryOnlyPool.bytesInUse > 0
        await kvBudget.memoryOnlyPool.settleHeldFilesForLoad()
        kvBudget.memoryOnlyPool.releaseAll(reason: .load)
        if releases { loadMemoryRetirement = NativeMemoryRetirementWindow() }
        await GlobalKVCacheBudget.releaseRetainedKVSegments()
        if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
    }

    /// Free memory (GB) for loading a model, via the shared OOM-safe arithmetic:
    /// clamped to real OS-available memory (`SystemMemory`) and minus any KV
    /// already promised to in-flight requests (`kvBudget`). See
    /// `ModelLoadAdmission` for the rationale.
    func availableMemoryGb(checkingNow: Bool = false) async -> Double {
        kvBudget.availableForLoadGb(checkingNow: checkingNow)
    }

    /// Touch the cached slot's last-used timestamp on access.
    func touchSlot(_ modelId: String) {
        slots[modelId]?.lastUsedAt = .now
    }

    func reserveSlot(_ modelId: String) {
        slotReservations[modelId, default: 0] += 1
        touchSlot(modelId)
    }

    func releaseSlot(_ modelId: String) {
        guard let count = slotReservations[modelId] else { return }
        // A request's end is its last use: idle time counts from there (`StandaloneServer+IdleUnload`).
        touchSlot(modelId)
        if count <= 1 {
            slotReservations.removeValue(forKey: modelId)
        } else {
            slotReservations[modelId] = count - 1
        }
        touchSlot(modelId)
    }

    /// I1: atomic `ensureLoaded + lookup + reserve`. All three steps
    /// happen inside this single actor-isolated method so a concurrent
    /// eviction cannot select the just-loaded model between
    /// `ensureModelLoaded` returning and the reservation being
    /// recorded. The returned `AcquiredModel` carries a one-shot
    /// release token; the caller (the engine's streaming task) MUST
    /// fire it exactly once when the request completes.
    ///
    /// Note: `ensureModelLoaded` can suspend and re-enter the actor
    /// (it awaits `loadContainer` etc.), so between an `await` and
    /// resumption another inflight method *could* call
    /// `evictLRUIdleSlot`. The reservation guard inside the
    /// evictor (`slotReservations[key] == 0`) is what makes this
    /// safe once we've bumped the count. We therefore lookup the
    /// slot *after* taking the reservation, then drop the
    /// reservation if the lookup somehow fails so a partial-acquire
    /// doesn't pin a missing model forever.
    func acquireModel(_ modelId: String) async throws -> MultiModelBatchSchedulerEngine.AcquiredModel {
        try throwIfRegrowUnloading(modelId)
        try GLM5NextLoadFaultState.requireHealthy(modelType: models.first { $0.id == modelId }?.modelType)
        try requireNativeMiMoNewWorkAllowed()
        if lifecycleDraining { throw MultiModelBatchSchedulerEngineError.queueFull("provider draining") }
        try throwIfMTPUpgradeDraining(modelId)
        do {
            try await ensureModelLoaded(modelId)
        } catch StandaloneServerError.modelNotFound {
            // StandaloneServerError never crosses the HTTP layer.
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        } catch is ModelRuntimeIneligibleError {
            // Permanently ineligible models are absent from the local catalog.
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        } catch let StandaloneServerError.capacityUnavailable(message) {
            // Cache full / memory-headroom / re-slice-floor / engine
            // refusal → 503 via mapInferenceErrorToStatus
            // (`.tokenBudgetExhausted` maps to 503, signalling
            // "transient, retry with backoff" so local clients back off
            // exactly like coordinator ones).
            throw MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(
                "token_budget_exhausted: \(message)"
            )
        }
        await waitForMTPUpgrade(modelId)
        try Task.checkCancellation()
        try requireNativeMiMoNewWorkAllowed()
        if lifecycleDraining { throw MultiModelBatchSchedulerEngineError.queueFull("provider draining") }
        try throwIfMTPUpgradeDraining(modelId)
        try throwIfRegrowUnloading(modelId)
        reserveSlot(modelId)
        guard let slot = slots[modelId], !evictingModels.contains(modelId) else {
            // Roll the reservation back; the model is gone (evicted
            // mid-load) and we cannot honor the acquisition.
            releaseSlot(modelId)
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        }
        let releaseClosure: @Sendable (String) async -> Void = { [weak self] mid in
            await self?.releaseSlot(mid)
        }
        let token: OneShotRelease
        do {
            token = try makeNativeMiMoReleaseToken(modelID: modelId)
                ?? OneShotRelease(release: releaseClosure, modelId: modelId)
        } catch {
            // Native validation happens before lease publication; this is the
            // sole existing reservation unwind for that refused acquisition.
            releaseSlot(modelId)
            throw error
        }
        // ONE ENGINE (v0.7.5): the entry carries the slot's v2 bridge — the
        // same serving path as ProviderLoop slots. No legacy scheduler is
        // constructed anywhere on this server.
        return MultiModelBatchSchedulerEngine.AcquiredModel(
            tokenizer: slot.tokenizer,
            releaseToken: token,
            modelType: slot.modelType,
            container: slot.container,
            diffusionContainer: slot.modelContainer.diffusion,
            isVLM: slot.isVLM,
            engineV2Bridge: slot.bridge,
            visionGate: VisionMemoryGate(
                kvBudget: kvBudget,
                fp16KVBytesPerToken: slot.sizing.fp16KVBytesPerToken,
                contextLength: slot.sizing.maxContextLength)
        )
    }

    /// Resolve tokenizer metadata for the OpenAI token-utility endpoints
    /// (`/tokenize`, `/detokenize`, `/apply-template`). Unlike
    /// `acquireModel`, this does NOT bump a reservation: tokenizer
    /// access is read-only and finishes synchronously inside the
    /// upstream handler, so eviction races are not a concern.
    func resolveTokenizer(
        _ modelId: String?
    ) async throws -> MultiModelBatchSchedulerEngine.TokenizerResolution {
        if let modelId, let slot = slots[modelId] {
            return .init(tokenizer: slot.tokenizer, modelType: slot.modelType)
        }
        if let modelId, slots[modelId] == nil {
            throw MultiModelBatchSchedulerEngineError.modelNotLoaded(modelId)
        }
        if let firstKey = slots.keys.sorted().first,
           let slot = slots[firstKey]
        {
            return .init(tokenizer: slot.tokenizer, modelType: slot.modelType)
        }
        throw MultiModelBatchSchedulerEngineError.noModelLoadedForTokenization
    }

    /// Sorted list of currently-resident model ids. Retained as an
    /// internal capacity-introspection helper for tests and any future
    /// "what is warm right now" surface — it is NOT what `/v1/models`
    /// returns (P2 #3): the discovery endpoint reports the advertised
    /// catalog via `advertisedModelIds()`.
    func loadedModelIds() -> [String] {
        slots.keys.filter { !evictingModels.contains($0) }.sorted()
    }

    /// Per-resident-slot MTP posture for the local `/metrics` endpoint —
    /// the same bridge snapshot the capacity tick feeds into
    /// `DaemonSlotPostureBuilder`, keyed by the registry's model id.
    func mtpSlotMetricsSamples() async -> [MTPSlotMetricsSample] {
        var samples: [MTPSlotMetricsSample] = []
        samples.reserveCapacity(slots.count)
        let bridges = slots.map { (model: $0.key, bridge: $0.value.bridge) }
            .sorted { $0.model < $1.model }
        for entry in bridges where !evictingModels.contains(entry.model) {
            guard let sample = await entry.bridge.localMetricsSample(model: entry.model),
                slots[entry.model]?.bridge === entry.bridge,
                !evictingModels.contains(entry.model) else { continue }
            samples.append(sample)
        }
        return samples
    }

    /// Sorted list of model ids the provider advertises in
    /// `/v1/models`. This is the catalog the operator configured the
    /// provider to serve (passed at init or via ``setModels(_:)``),
    /// not the currently-loaded subset.
    ///
    /// P2 #3: `/v1/models` is a discovery endpoint — clients hit it
    /// before their first request to pick a valid model id. An empty
    /// list at cold start (when no model is resident) would make them
    /// give up. The pre-MLXLMServer implementation returned the
    /// catalog here; this method restores that behaviour.
    func advertisedModelIds() -> [String] {
        models.map { $0.id }.sorted()
    }

    func computeStandaloneWeightHash(
        modelPath: URL, modelId: String, required: Bool
    ) async -> String? {
        guard required else { return nil }
        let override = v2TestHooks?.computeWeightHash
        return await Task.detached(priority: .utility) {
            let hash = override != nil
                ? override!(modelPath, modelId)
                : WeightHasher.computeHash(snapshotDir: modelPath, modelID: modelId)
            return SSDPrefixCacheFactory.verifiedWeightHash(hash)
        }.value
    }

    /// Load a model if it isn't already resident. Request loads may evict idle
    /// slots; startup preloads pass `allowEviction = false` to preserve earlier
    /// warm models while still using the authoritative memory gate.
    func ensureModelLoaded(_ modelId: String, allowEviction: Bool = true) async throws {
        try GLM5NextLoadFaultState.requireHealthy(modelType: models.first { $0.id == modelId }?.modelType)
        try requireNativeMiMoNewWorkAllowed()
        await waitForMTPUpgrade(modelId)
        try requireNativeMiMoNewWorkAllowed()
        try ModelRuntimeRequirements.requireLocalEligible(
            modelID: modelId,
            modelType: models.first { $0.id == modelId }?.modelType,
            hardware: config.hardware,
            available: config.runtimeCapabilities)
        try Task.checkCancellation()
        if slots[modelId] != nil, !evictingModels.contains(modelId) {
            touchSlot(modelId)
            return
        }

        if modelsLoading.contains(modelId) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                loadingWaiters[modelId, default: []].append(cont)
            }
            try Task.checkCancellation()
            if slots[modelId] != nil, !evictingModels.contains(modelId) {
                touchSlot(modelId)
                return
            }
            try await ensureModelLoaded(modelId, allowEviction: allowEviction)
            return
        }

        guard let modelInfo = models.first(where: { $0.id == modelId }) else {
            throw StandaloneServerError.modelNotFound(modelId)
        }
        // Outside production's build, no model loads beside production serving on this Mac (`ClusterGPUHold`): refused
        // here, before any eviction, weight hash or load reservation. A loaded model keeps serving.
        if let reason = (v2TestHooks?.productionServes ?? { ClusterGPUHold.productionServesHere() })() {
            throw InferenceError.modelLoadFailed(reason)
        }

        // Loud insurance behind the init/setModels filter: a model without
        // a CBv2 adapter must never reach engine construction (v0.7.5
        // fail-loud — there is no legacy engine to degrade onto).
        guard GLM5NextLocalQualification.isSupportedLocally(model: modelInfo)
            || isSyntheticNativeMiMoUnderTest(modelInfo) else {
            standaloneLogger.error(
                "Model '\(modelId)' (model_type \(modelInfo.modelType ?? "unknown")) has no CBv2 adapter — refusing to load")
            throw StandaloneServerError.modelNotFound(modelId)
        }

        guard let modelPath = nativeMiMoTestDirectory(for: modelInfo)
            ?? ModelScanner.resolveLocalPath(modelID: modelId) else {
            throw StandaloneServerError.modelNotFound(modelId)
        }
        let glmLocal: GLM5NextServingPlan?
        if GLM5NextPromptPolicy.applies(modelType: modelInfo.modelType) {
            let local = try GLM5NextLocalQualification.resolveLocalPlan(modelID: modelId, directory: modelPath)
            guard ModelScanner.glm5NextLoadQuotationIsCurrent(
                modelInfo, directory: local.plan.weights.directory) else {
                throw GLM5NextManagedLoadError.admission
            }
            glmLocal = local
        } else { glmLocal = nil }
        let glmPlan = glmLocal?.plan
        var glmOwnership: GLM5NextArtifactOwnership? = nil
        defer { glmOwnership?.release() }
        let estimatedLoadGb = GLM5NextLoadFunnel.estimatedWeightsGb(scanned: modelInfo.estimatedMemoryGb, plan: glmPlan)
        let nativeLoad: MiMoV26ServingLoad?
        if modelInfo.modelType == "mimo_v2" {
            guard let inspected = try MiMoV26OrdinaryServingPolicy.inspect(directory: modelPath, budget: kvBudget) else {
                throw MiMoV26ServingLoadError.nativeOwnerMismatch
            }
            nativeLoad = inspected
        } else { nativeLoad = nil }
        var mtpPreparation: SpecDecPreparation
        if let glmPlan {
            mtpPreparation = try GLM5NextLoadFunnel.preparation(plan: glmPlan,
                mode: config.mtpMode, externalPath: config.mtpDrafterPath)
            try GLM5NextLoadFunnel.requireNativeMTP(mtpPreparation)
        } else if let nativeLoad {
            mtpPreparation = try MiMoV26ServingLoad.preparation(mode: config.mtpMode,
                externalPath: config.mtpDrafterPath,
                embeddedArtifactDeclared: nativeLoad.hasEmbeddedMTP)
        } else {
            mtpPreparation = await specDecPreparation(modelId: modelId, modelInfo: modelInfo, modelDirectory: modelPath)
        }

        // Re-check residency and in-flight loads after the preparation await:
        // a concurrent request for the same cold model can pass the checks
        // above, complete its ENTIRE load (returning `isLoadingAny` to false)
        // and install the slot while this task was suspended. Without this
        // recheck the continuation would skip the load gate's residency check
        // and start a second load of an already-resident model.
        if slots[modelId] != nil, !evictingModels.contains(modelId) {
            touchSlot(modelId)
            return
        }
        if modelsLoading.contains(modelId) {
            try await ensureModelLoaded(modelId, allowEviction: allowEviction)
            return
        }

        // Serialize loads so concurrent requests for different models don't
        // interleave and overcommit unified memory.
        while isLoadingAny {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                loadGateWaiters.append(cont)
            }
            try Task.checkCancellation()
            try GLM5NextLoadFaultState.requireHealthy(modelType: modelInfo.modelType)
            if slots[modelId] != nil, !evictingModels.contains(modelId) {
                touchSlot(modelId)
                return
            }
        }
        try GLM5NextLoadFaultState.requireHealthy(modelType: modelInfo.modelType)
        glmOwnership = try glmPlan.map { try GLM5NextArtifactOwnership.acquire(plan: $0) }
        isLoadingAny = true
        let deviceActivity = kvBudget.serviceBudget.beginUnboundedActivity()
        var retainGLMActivity = false
        defer { if !retainGLMActivity { deviceActivity.finish() } }
        // Re-validate membership AFTER the suspensions above (spec-dec
        // preparation, the load-gate wait): a concurrent `setModels` can
        // have removed this model and relaxed the reserve to the remaining
        // set's floor; the stale `modelInfo` must not re-enter the basis
        // through the marker. No suspension between here and the insert.
        guard models.contains(where: { $0.id == modelId }) else {
            isLoadingAny = false
            releaseLoadGateWaiters()
            throw StandaloneServerError.modelNotFound(modelId)
        }

        if let nativeLoad {
            try await loadNativeMiMoSlot(modelID: modelId, modelInfo: modelInfo,
                directory: modelPath, load: nativeLoad, preparation: mtpPreparation,
                allowEviction: allowEviction)
            return
        }
        let pendingLoadID = "pending-load:\(modelId)"
        var pendingLoad: PendingModelLoadLease?
        // GLM owners an unproven retirement must retain, and the unpublished
        // weight bytes charged to them (the claimed load quotation).
        var glmNewcomer: EngineV2NewcomerBox?
        var glmBundle: ProviderEngineBundle?
        var glmWeightBytes: UInt64 = 0
        modelsLoading.insert(modelId)
        // The marker joins the reserve basis: push the (possibly raised)
        // floor to the KV budget actor BEFORE the gate and allocation, as
        // the provider does at its modelsLoading transitions, so KV admitted
        // during the load never consumes the activation headroom this
        // model needs.
        await pushActivationReserve()
        do {
            try Task.checkCancellation()
            try await evictIfNeededForLoad(allowEviction: allowEviction)
            let targetRequiredGb = ModelLoadAdmission.requiredToLoadGb(
                    // Includes the validated native load-copy envelope or
                    // legacy padding; never substitute bare steady residency.
                    weightsGb: estimatedLoadGb,
                    // Cap-aware: activation reserve + min serveable KV, so a model
                    // that loads can actually serve (matches the runtime KV gate).
                    headroomGb: Double(
                        UnifiedMemoryCap.loadHeadroomBytes(
                            activationReserveBytes: resolvedActivationReserveBytes))
                        / (1024.0 * 1024.0 * 1024.0))
            try await ensureMemoryHeadroomForLoad(
                requiredGb: targetRequiredGb,
                waitForQwen4Retirement: Qwen4SupportPolicy.isQwen4ModelType(modelInfo.modelType),
                allowEviction: allowEviction)
            // Inline assistants ride the target checkpoint's own shards,
            // already counted in estimatedMemoryGb -> targetRequiredGb; only
            // separately staged assistants add bytes on top
            // (SpecDecArtifact.additionalWeightBytes).
            if let artifact = mtpPreparation.artifact,
                artifact.additionalWeightBytes > 0
            {
                if !ProviderLoop.assistantMemoryFits(
                    availableGb: await availableMemoryGb(),
                    targetRequiredGb: targetRequiredGb,
                    assistantBytes: artifact.residentBytes)
                {
                    mtpPreparation = mtpPreparation.fallingBack(
                        .assistantMemoryUnavailable)
                    standaloneLogger.warning(
                        "mtp: model=\(modelId) fallback reason=\(MTPFallbackReason.assistantMemoryUnavailable.rawValue) assistant_bytes=\(artifact.residentBytes)")
                }
            }
            var extraWeightBytes = mtpPreparation.artifact?.additionalWeightBytes ?? 0
            try Task.checkCancellation()

            var pendingLoadBytes = GLM5NextLoadFunnel.pendingBytes(
                scanned: modelInfo.estimatedMemoryGb, plan: glmPlan, extra: extraWeightBytes)
            pendingLoad = await kvBudget.claimPendingLoad(
                requestID: pendingLoadID, weightBytes: pendingLoadBytes)
            if pendingLoad == nil, extraWeightBytes > 0 {
                mtpPreparation = mtpPreparation.fallingBack(.assistantMemoryUnavailable)
                extraWeightBytes = 0
                pendingLoadBytes = GLM5NextLoadFunnel.pendingBytes(
                    scanned: modelInfo.estimatedMemoryGb, plan: glmPlan, extra: 0)
                pendingLoad = await kvBudget.claimPendingLoad(
                    requestID: pendingLoadID, weightBytes: pendingLoadBytes)
            }
            guard let acceptedLoad = pendingLoad else {
                throw StandaloneServerError.capacityUnavailable(
                    "Insufficient memory for '\(modelId)' at final load admission")
            }
            pendingLoadLeases[modelId] = acceptedLoad
            if glmPlan != nil { glmWeightBytes = pendingLoadBytes }

            try await v2TestHooks?.beforeWeightLoad?(modelId)
            CoreImageProgramFolder.shared.prepare()
            let kernelWarmup = KernelWarmup.start(modelID: modelId, modelType: modelInfo.modelType)
            ImageResizeWarmup.start(modelID: modelId, directory: modelPath)
            defer {
                kernelWarmup.finish()
                PagedKernelPreflight.dropEarly()
            }
            let reusableSSDRequested = PrefixCachePolicy.requiresLoadHashBracket(
                modelId: modelId, modelDirectory: modelPath)
            let artifactIdentityRequired = glmPlan != nil || reusableSSDRequested
                || verifiedLoadTestHooks != nil
                || ServingPerformanceProfiles.requiresArtifactHash(modelID: modelId)
                || DeadlinePerformanceProfiles.requiresArtifactHash(modelID: modelId)
            // The managed GLM load SHA-256-verifies every manifest file before
            // serving; its verified digest replaces both bracketing passes.
            // Any other load reads the files once and checks the weights
            // against that read as it loads them (`VerifiedLocalLoad`).
            let verifiedLoad =
                artifactIdentityRequired && glmPlan == nil && v2TestHooks?.computeWeightHash == nil
                    && VerifiedLocalLoad.isEnabled()
                ? await VerifiedLocalLoad.read(
                    directory: modelPath, mode: verifiedLoadTestHooks?.readMode,
                    priority: VerifiedReadMode.priority(anotherModelIsLoaded: !slots.isEmpty),
                    early: await startupReading.take(modelId, directory: modelPath),
                    kept: startupReading.holdsWeights(of: modelId)
                        ? HeldWeightNames.taken(byLoadOf: modelId, in: modelPath) : verifiedLoadTestHooks?.kept) : nil
            var preLoadArtifactHash: String?
            if let verifiedLoad {
                preLoadArtifactHash = SSDPrefixCacheFactory.verifiedWeightHash(verifiedLoad.digest)
            } else {
                preLoadArtifactHash = await computeStandaloneWeightHash(
                    modelPath: modelPath, modelId: modelId,
                    required: artifactIdentityRequired && glmPlan == nil)
            }
            try verifiedLoadTestHooks?.afterRead(modelPath)
            if let glmPlan { try glmPlan.weights.recheck() }
            // Hard-fail without Metal: CPU inference is not acceptable, and
            // with no legacy engine left this is a load failure, not a log
            // line (mirrors ProviderLoop.ensureModelLoaded).
            _ = try GPUEnforcement.requireMetal()
            let slotIsVLM = ProviderLoop.modelIsVLM(at: modelPath, modelID: modelId)
            if let acceptedLoad = pendingLoad, !(await kvBudget.recheckPendingLoad(acceptedLoad)) {
                // Weights kept from the read count as used memory here, beside
                // the room asked for the same weights: go on without them.
                let dropped = verifiedLoad?.dropHeldWeights() == true
                let fits = dropped ? await kvBudget.recheckPendingLoad(acceptedLoad) : false
                guard fits else {
                    throw StandaloneServerError.capacityUnavailable(
                        "Insufficient memory for '\(modelId)' at allocation: load headroom changed")
                }
            }
            guard Qwen4ExpLoadFootprint.isCurrent(modelInfo, directory: modelPath) else {
                throw StandaloneServerError.capacityUnavailable(
                    "Native Qwen4 loading footprint changed after admission; rescan the model")
            }
            try Task.checkCancellation()
            // Ownership box (Codex-review unwind ordering): every later
            // access to the loading container goes through this box so
            // failure paths can drop the LAST strong reference to the weights
            // BEFORE survivor grants are restored/regrown. Never bind
            // `borrow()` to a long-lived local — that would keep the weights
            // alive past `release()`.
            let glmLoad: GLM5NextManagedLoad?
            if let glmPlan, let pendingLoad {
                glmLoad = try await GLM5NextManagedLoad.adopting(plan: glmPlan, budget: kvBudget,
                    permit: pendingLoad, artifactOwnership: glmOwnership)
            } else { glmLoad = nil }
            let observer = WeightLoadObserver(
                willReadWeights: {
                    EarlyEnginePreparation.startKernelTest(
                        for: $0, modelID: modelId, modelType: modelInfo.modelType)
                },
                didReadWeights: { [verifiedLoadTestHooks, startupReading] files in
                    verifiedLoad?.didLoad(files)
                    verifiedLoadTestHooks?.afterWeights(modelPath)
                    startupReading.weightsAreInPlace { directory, _ in
                        VerifiedWeightFiles.read(snapshotDir: directory)
                    }
                },
                willTimeKernels: { [startupReading] in
                    startupReading.waitUntilRead()
                    kernelWarmup.waitUntilCompiled()
                    ImageResizeWarmup.waitUntilResized()
                    PagedKernelPreflight.waitForEarly()
                })
            // The model has its digest and nothing refused the load: from here
            // on, and not before, its weights may come from the read.
            if let accepted = preLoadArtifactHash { verifiedLoad?.openHeldWeights(accepted: accepted) }
            let newcomer = EngineV2NewcomerBox(
                try await WeightLoadObserver.$current.withValue(observer) {
                    try await ModelContainerLoading.loadServingContainer(
                        from: modelPath, modelID: modelId, nativeGLM5Load: glmLoad)
                })
            if glmPlan != nil { glmNewcomer = newcomer }
            try Task.checkCancellation()
            let postLoadArtifactHash: String?
            if let glmPlan, let glmLoad {
                postLoadArtifactHash = await glmLoad.verifiedArtifactSHA256
                try ProviderLoop.requireGLM5NextLoadedArtifact(hash: postLoadArtifactHash, plan: glmPlan)
                preLoadArtifactHash = postLoadArtifactHash
            } else if let verifiedLoad {
                postLoadArtifactHash = SSDPrefixCacheFactory.verifiedWeightHash(
                    await verifiedLoad.hashAfterLoad(modelID: modelId))
            } else {
                postLoadArtifactHash = await computeStandaloneWeightHash(
                    modelPath: modelPath, modelId: modelId, required: artifactIdentityRequired)
            }
            let modelArtifactSHA256: String?
            let cacheEligibleWeightHash: String?
            if artifactIdentityRequired {
                switch ProviderLoop.loadWeightHashDecision(
                    preLoadHash: preLoadArtifactHash,
                    postLoadHash: postLoadArtifactHash
                ) {
                case .matched(let bracketed):
                    modelArtifactSHA256 = bracketed
                    cacheEligibleWeightHash = reusableSSDRequested ? bracketed : nil
                case .unavailable:
                    standaloneLogger.warning(
                        "Artifact qualification and reusable SSD cache disabled for \(modelId) on this load — cryptographic weight hash unavailable")
                    modelArtifactSHA256 = nil
                    cacheEligibleWeightHash = nil
                case .changed:
                    await newcomer.releaseAfterExternalResources()
                    if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                    throw StandaloneServerError.capacityUnavailable(
                        "Model '\(modelId)' changed while verifying its loaded artifact — unloaded")
                }
            } else {
                modelArtifactSHA256 = nil
                cacheEligibleWeightHash = nil
            }

            // Scheduler-free sizing snapshot: weight bytes + the engine-truth
            // fp16 KV rate + context window — everything the re-slice and
            // bridge need.
            let targetSizing: SlotSizingSnapshot
            if let glmLocal {
                targetSizing = try glmLocal.boundedSizing(
                    await GLM5NextLoadFunnel.sizing(container: newcomer.borrow(), defaultMaxTokens: Self.slotDefaultMaxTokens))
                mtpPreparation = try await EngineV2SlotFactory.glm5NextInlinePreparation(container: newcomer.borrow(),
                    enabled: mtpPreparation.status.configured && mtpPreparation.status.reason == nil)
                try GLM5NextLoadFunnel.requireNativeMTP(mtpPreparation)
            } else {
                targetSizing = try await newcomer.borrowModel().sizing(
                    modelPath: modelPath, defaultMaxTokens: Self.slotDefaultMaxTokens)
            }
            // The loaded weights are now reflected in MLX memory, so transfer
            // accounting from the pending estimate to the live memory snapshot.
            if let acceptedLoad = pendingLoad, !(await kvBudget.reducePendingLoad(
                acceptedLoad, remainingWeightBytes: extraWeightBytes)) {
                await newcomer.releaseAfterExternalResources()
                throw StandaloneServerError.capacityUnavailable("Model load ownership changed during setup")
            }
            let tokenizer = try await newcomer.borrowModel().tokenizerHandle(
                modelType: modelInfo.modelType, directory: modelPath)
            if Task.isCancelled {
                await newcomer.releaseAfterExternalResources()
                if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                throw CancellationError()
            }
            // Trim the cold-load buffer pool BEFORE measuring: a fresh load leaves
            // transient buffers in MLX cacheMemory (no forward pass has trimmed
            // them yet), which would otherwise inflate "used" and false-reject a
            // serveable model. Mirrors ProviderLoop's clearCache-then-measure.
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            // Post-load measured-headroom guard (mirrors ProviderLoop): the load
            // gate admitted on an estimate; now that weights are resident, reject
            // a model with no serveable KV headroom under the cap rather than
            // publish a "loaded but every request rejected" model. Serialized by
            // isLoadingAny, so the MLX measurement reflects this load.
            let postLoadHeadroomBytes = postLoadKVHeadroomBytes
            if !UnifiedMemoryCap.loadIsServeable(measuredLiveKVHeadroomBytes: postLoadHeadroomBytes) {
                let headroomGb = String(
                    format: "%.1f", Double(postLoadHeadroomBytes) / (1024.0 * 1024.0 * 1024.0))
                let minGb = String(
                    format: "%.1f", Double(UnifiedMemoryCap.minimumLoadKVBytes) / (1024.0 * 1024.0 * 1024.0))
                // Pre-shrink failure: no grants were mutated, so ordering is
                // moot — but drop the weights promptly all the same.
                await newcomer.releaseAfterExternalResources()
                if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                throw StandaloneServerError.capacityUnavailable(
                    "Model '\(modelId)' loaded but has insufficient KV headroom under the memory cap "
                    + "(\(headroomGb) GB free, need \(minGb) GB to serve) — unloaded")
            }

            // ONE ENGINE: re-slice co-resident KV grants and build this
            // model's CBv2 engine + bridge with the newcomer's grant.
            // THROWS on any construction failure — refusal telemetry has
            // already fired, and the newcomer's weights are already released
            // + existing grants restored inside the catch (unwind ordering)
            // — the catch below just surfaces it as a 503-shaped capacity
            // error.
            // Both attempts use the same target and verified cache identity.
            // Only the optional assistant preparation changes on fallback.
            func buildSlot(preparation: SpecDecPreparation) async throws -> SlotBuild {
                try await resliceAndBuildBundle(
                    modelId: modelId,
                    modelType: modelInfo.modelType,
                    isVLM: slotIsVLM,
                    modelDirectory: modelPath,
                    newcomer: newcomer,
                    tokenizer: tokenizer,
                    targetSizing: targetSizing,
                    specDecPreparation: preparation,
                    modelArtifactSHA256: modelArtifactSHA256,
                    cacheEligibleWeightHash: cacheEligibleWeightHash)
            }
            var slotBuild: SlotBuild
            do {
                slotBuild = try await buildSlot(preparation: mtpPreparation)
            } catch let error as StandaloneServerError {
                if glmPlan != nil, GLM5NextLoadFunnel.isUnproven(error) { throw error }
                if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                throw error
            } catch {
                if glmPlan != nil, GLM5NextLoadFunnel.isUnproven(error) { throw error }
                if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                throw StandaloneServerError.capacityUnavailable(
                    "Model '\(modelId)' loaded but its v2 engine construction failed: \(error) — unloaded")
            }
            // Weight loading has ended, but keep the minimum-KV allowance
            // through post-build checks and any target-only rebuild.
            if let acceptedLoad = pendingLoad {
                await kvBudget.reducePendingLoad(acceptedLoad, remainingWeightBytes: 0)
            }
            var bundle = slotBuild.bundle
            var sizing = slotBuild.sizing
            var bridge = bundle.bridge
            if glmPlan != nil {
                glmBundle = bundle
                // Never publish (or rebuild into) an ownerless target-only GLM engine.
                guard await GLM5NextLoadFunnel.servesWithNativeOwner(bundle) else {
                    try await unwindBuiltSlotAndRegrow(bundle: bundle, newcomer: newcomer)
                    throw GLM5NextManagedLoadError.nativeMTPRequired
                }
            }

            // Post-BRIDGE measured-headroom re-guard (mirrors ProviderLoop):
            // engine construction/JIT may retain load-time memory beyond the
            // weights. Re-measure so a box with no serveable KV tears down
            // instead of publishing a model whose every request is rejected.
            // BACKEND-AWARE: a PAGED slot commits only its conservative
            // physical plan. Require both a useful pool and residual
            // whole-machine headroom after the build.
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            var postBridgeHeadroom = postLoadKVHeadroomBytes
            var postBridgeServeable = KVHeadroomProbe.postBuildServeable(
                kvBackendKind: bridge.kvBackendKind,
                pagedPoolBytes: await bridge.kvBackendPoolBytes(),
                measuredHeadroomBytes: postBridgeHeadroom)
            #if DEBUG
                if glmPlan != nil, let probe = glm5NextPostBuildProbeForTesting {
                    postBridgeServeable = try await probe(bridge) && postBridgeServeable
                }
            #endif
            let runtimeMTPActive = await bridge.mtpStatusSnapshot().active
            // GLM has no target-only fallback: a failed guard unwinds below.
            if glmPlan == nil, bundle.mtpStatus.active,
                !postBridgeServeable || !runtimeMTPActive
            {
                let reason: MTPFallbackReason = runtimeMTPActive
                    ? .assistantPostBuildHeadroom : .engineInactive
                standaloneLogger.warning(
                    "mtp: model=\(modelId) fallback reason=\(reason.rawValue); rebuilding target-only")
                try await GLM5NextRetirement.beforeRelease(bridge)
                bundle.releaseAssistant()
                if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                do {
                    slotBuild = try await buildSlot(preparation: mtpPreparation.fallingBack(reason))
                } catch {
                    await resliceGrowSurvivors()
                    if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                    throw StandaloneServerError.capacityUnavailable(
                        "Model '\(modelId)' MTP fallback engine construction failed: \(error) — unloaded")
                }
                bundle = slotBuild.bundle
                    sizing = slotBuild.sizing
                bridge = bundle.bridge
                if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
                postBridgeHeadroom = postLoadKVHeadroomBytes
                postBridgeServeable = KVHeadroomProbe.postBuildServeable(
                    kvBackendKind: bridge.kvBackendKind,
                    pagedPoolBytes: await bridge.kvBackendPoolBytes(),
                    measuredHeadroomBytes: postBridgeHeadroom)
            }
            if !postBridgeServeable {
                let headroomGb = String(
                    format: "%.1f", Double(postBridgeHeadroom) / (1024.0 * 1024.0 * 1024.0))
                // Retire the bridge, release the newcomer's weights, THEN
                // regrow survivors — in that order (Codex review): regrowing
                // while the aborted newcomer's weights are still resident
                // would let Σ(grants) exceed the true fleet budget.
                try await unwindBuiltSlotAndRegrow(bundle: bundle, newcomer: newcomer)
                throw StandaloneServerError.capacityUnavailable(
                    "Model '\(modelId)' loaded but its engine build left insufficient "
                    + "KV headroom under the memory cap (\(headroomGb) GB free) — unloaded")
            }

            // Guards passed — NOW publish the slot.
            guard let installContainer = newcomer.modelContainer else {
                // Unreachable (the box is drained only on failure paths) —
                // defensive so a wiring bug can never publish a slot with no
                // container.
                try await unwindBuiltSlotAndRegrow(bundle: bundle, newcomer: newcomer)
                throw StandaloneServerError.capacityUnavailable(
                    "internal: newcomer container missing at install for '\(modelId)'")
            }
            slots[modelId] = CachedSlot(
                bundle: bundle,
                modelContainer: installContainer,
                tokenizer: tokenizer,
                modelType: modelInfo.modelType,
                isVLM: slotIsVLM,
                sizing: sizing,
                lastUsedAt: .now,
                modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash)
            if let pendingLoad {
                await kvBudget.finishPendingLoad(pendingLoad)
                if pendingLoadLeases[modelId]?.owner == pendingLoad.owner {
                    pendingLoadLeases.removeValue(forKey: modelId)
                }
            }
            slots[modelId]?.verifiedLoad = verifiedLoad
            standaloneLogger.info("Lazy-loaded model: \(modelId) (engine_v2)")

            modelsLoading.remove(modelId)
            // The marker leaves the reserve basis (the slot now carries the
            // model's floor); keep the KV budget actor on the live figure.
            await pushActivationReserve()
            isLoadingAny = false
            for waiter in loadingWaiters.removeValue(forKey: modelId) ?? [] {
                waiter.resume()
            }
            releaseLoadGateWaiters()
            await applyDeferredModelsIfNeeded()
        } catch {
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
                throw error
            }
            if glmPlan != nil, let glmNewcomer { await glmNewcomer.releaseAfterExternalResources() }
            modelsLoading.remove(modelId)
            // The failed load's marker leaves the basis: relax the KV
            // budget actor with it (no-op when the floor didn't move).
            await pushActivationReserve()
            isLoadingAny = false
            // Idempotent when the reservation was never placed or was already
            // handed off to MLX's live-memory view after a successful load.
            if let pendingLoad {
                await kvBudget.finishPendingLoad(pendingLoad)
                if pendingLoadLeases[modelId]?.owner == pendingLoad.owner {
                    pendingLoadLeases.removeValue(forKey: modelId)
                }
            }
            // Release pool buffers a failed load left behind.
            if nativeMiMoReclaimAllowed { MLX.Memory.clearCache() }
            let loadError: any Error = error as? GLM5NextManagedLoadError == .admission
                ? StandaloneServerError.capacityUnavailable("Insufficient memory for '\(modelId)' at native GLM allocation") : error
            for waiter in loadingWaiters.removeValue(forKey: modelId) ?? [] {
                waiter.resume(throwing: loadError)
            }
            releaseLoadGateWaiters()
            // The failed load restored the previous grants: if `setModels`
            // moved the floor meanwhile, re-size them under it now.
            await applyDeferredModelsIfNeeded()
            throw loadError
        }
    }

    func releaseLoadGateWaiters() {
        let waiters = loadGateWaiters
        loadGateWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

// MARK: - The regrow's reads (`EngineV2RegrowHost`)

extension StandaloneServer: EngineV2RegrowHost {
    func regrowReclamationAllowed() -> Bool { nativeMiMoReclaimAllowed }

    func regrowRefreshHostMemoryBudget() {
        kvBudget.memoryOnlyPool.updateBudget(fleetKVHeadroomBytes: fleetKVBudgetBytes(extraWeightBytes: 0))
    }

    func regrowFleetBudget(durable: Bool, excluding modelIDs: Set<String>) -> UInt64 {
        fleetKVBudgetBytes(extraWeightBytes: 0, excludingModelIDs: modelIDs, excludingTransientReservations: durable)
    }

    func regrowSurvivors() async -> [EngineV2RegrowSurvivor] {
        await existingSlotGrants(excludingModelId: "")
            .filter { !regrowPendingUnload.contains($0.slot.modelId) }
            .map {
                EngineV2RegrowSurvivor(slot: $0.slot, previousGrant: $0.previousGrant,
                    minimumGrantBytes: $0.minimumGrantBytes, bridge: $0.bridge)
            }
    }

    /// Idle = no request, reservation or load on it, as the LRU eviction
    /// requires; requests or reservations only = in flight; an eviction, an
    /// MTP upgrade target or a retained GLM owner = never a victim, nor
    /// (`kept`) a victim that turned busy earlier in this regrow.
    func regrowPlanSlot(_ survivor: EngineV2RegrowSurvivor, kept: Bool) async -> EngineV2KVSizing.RegrowSlot {
        let id = survivor.slot.modelId
        let lastUsed = slots[id]?.lastUsedAt ?? .now
        let tier: EngineV2KVSizing.RegrowVictimTier
        if kept || Self.isRetainedGLM5Next(survivor.bridge) || evictingModels.contains(id)
            || isMTPUpgradeTargetRetained(id) {
            tier = .never
        } else if (slotReservations[id] ?? 0) > 0 {
            tier = .inFlightOnly
        } else {
            tier = await survivor.bridge.activeRequestCount() > 0 ? .inFlightOnly : .idle
        }
        return .init(slot: survivor.slot, previousGrant: survivor.previousGrant, floor: survivor.minimumGrantBytes,
            lastUsed: lastUsed, loadedAt: slots[id]?.loadedAt ?? lastUsed, tier: tier)
    }

    /// Resident, with no reservation, eviction, MTP upgrade or retained GLM
    /// owner on it.
    func regrowVictimIsIdle(_ survivor: EngineV2RegrowSurvivor) -> Bool {
        let id = survivor.slot.modelId
        return slots[id] != nil && (slotReservations[id] ?? 0) == 0 && !evictingModels.contains(id)
            && !isMTPUpgradeTargetRetained(id) && !Self.isRetainedGLM5Next(survivor.bridge)
    }

    func regrowIsResident(_ modelId: String) -> Bool { slots[modelId] != nil }

    /// The victim's eviction, behind the load gate like every eviction.
    func performRegrowUnload(_ modelId: String) async -> Bool {
        while isLoadingAny {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                loadGateWaiters.append(cont)
            }
        }
        isLoadingAny = true
        var evicted = false
        if let bridge = slots[modelId]?.bridge {
            evicted = await evictSlot(modelId, bridge: bridge, usedBefore: nil)
        }
        isLoadingAny = false
        releaseLoadGateWaiters()
        return evicted
    }

    func regrowLog(_ event: EngineV2RegrowEvent) {
        switch event {
        case .unloadingIdle(let id):
            standaloneLogger.info("regrow: unloading idle \(id): the survivors' floors exceed the durable fleet KV budget")
        case .workAtZero(let id):
            standaloneLogger.warning("regrow: \(id) had work at ceiling 0; its grant is restored")
        case .replanning(let missed):
            standaloneLogger.info("regrow: \(missed.joined(separator: ", ")) turned busy; re-planning without them as victims")
        case .shortfall(let bytes, let fleetBudget):
            standaloneLogger.warning("regrow: survivors fall \(bytes) bytes short of their floors within the \(fleetBudget)-byte fleet KV budget; kept at the re-slice split")
        case .notUnloaded(let id):
            standaloneLogger.warning("regrow: \(id) was not unloaded; re-planning the regrow")
        }
    }
}
