// Copyright © 2026 Eigen Labs.
//
// Shared state and initialization for one provider model engine.
// Submission and admission live in +Submission / +Admission; cancellation and
// shutdown in +Lifecycle; KV grants in +Resizing; request IDs in +Identity.
// +Events translates the engine stream; +Accounting records usage and rates.

import Foundation
import MLXLMCommon
import Metal
import ProviderCoreFoundation

/// Bridges one `CBv2Engine` (one loaded model) to the provider's
/// `GenerationEvent` streaming surface.
///
/// Event contract (fixture-pinned in `EngineV2BridgeTests`):
///   * text deltas       → `.chunk(text)` (empty deltas suppressed)
///   * finish stop/length→ `.info(prompt, completion, tps, reason)` then
///                         finish (reason "stop"/"length" preserved)
///   * cancelled         → `.info(usage, reason: nil)` if any tokens were
///                         produced, then `.error("request cancelled")`
///   * engine error      → `.error(message)` (no `.info`)
///   * admission failure → single `.error("token_budget_exhausted: …")`
///   * stream torn down  → `.error("request stream closed by engine teardown")`
public actor EngineV2Bridge {

    // MARK: - Immutable configuration

    /// Shutdown drains and releases the engine before the slot owner purges
    /// MLX cache or grows the surviving models' memory grants.
    let draftMiMoImageConfiguration: Data?
    let clusterGLMImageConfiguration: Data?
    /// GLM images and video on the tensor-parallel pair (`ClusterGLMMedia`):
    /// present only when both ranks serve the media contract.
    let clusterGLMMediaIngress: DistributedGLMMediaIngress?
    let clusterQwenMediaIngress: DistributedQwenMediaIngress?
    let clusterQwenMediaHostBudget: GlobalKVCacheBudget?
    /// Entries survive terminal HTTP events and are removed only by refused
    /// admission cleanup or definitive generation retirement.
    var qwenMediaHostResources: [String: (DistributedQwenMediaLifetime, DistributedQwenMediaLifetime.Submission)] = [:]
    var ownedEngine: (any CBv2Engine)?
    struct NativeShutdownIdentity: Equatable {
        let engineID: UUID
        let contractID: UUID
    }
    // Native-only closing state. Unknown completion retains the real engine
    // and consumers; a missing engine is never used as a fake drain receipt.
    var nativeShutdownClosed = false
    var nativeShutdownInProgress = false
    /// Closed once the bridge's installation retained a native fault, by the
    /// installation's owner as it publishes the quarantine: no submission
    /// commits after that (`canSubmitWithNativeOwner`), and
    /// `fenceAfterRetainedFault` cancels the rows committed before it.
    nonisolated let retainedFaultFence = EngineV2RetainedFaultFence()
    // Forecast invalidation follows real native teardown, including retained
    // faults/pending host consumers; it is never a memory-release receipt.
    var nativeShutdownActivity: WholeMacUnboundedActivity?
    var nativeShutdownIdentity: NativeShutdownIdentity?
    var nativeShutdownResult: CBv2NativeShutdownOutcome?
    // The validated SDK proof can arrive before host consumers finish. Keep
    // it separate from the stronger final bridge result; never upgrade a fault.
    var nativeSDKQuiescentReceipt: CBv2NativeShutdownReceipt?
    var nativeShutdownTasks: [Task<Void, Never>] = []
    var nativeTransferredRetirementTasks: [UUID: Task<Void, Never>] = [:]
    // The registry/transaction owns the bridge, never the reverse. Keep an
    // immutable identity marker even if the weak owner disappears, so missing
    // managed ownership cannot silently select legacy admission.
    weak var nativeTransaction: MiMoV26NativeLoadTransaction?
    var nativeTransactionID: UUID?
    let glm5NextNativeOwner: GLM5NextNativeOperationOwner?
    /// One GLM step's setup bytes. The engine charges step scratch from the
    /// same ledger as requests, so request admission leaves this much free.
    var glm5NextStepSetupBytes = 0
    /// Only queried after a refusal. This hypothetical grant never admits a request.
    var glmSoloGrant: (@Sendable () async -> UInt64?)?
    /// GLM requests between the capacity gate and `active`.
    var glm5NextGateReservations: [String: Int] = [:]
    var supportsNativeReasoningBudgets: Bool {
        !servesDistributedPair && ownedEngine?.supportsReasoningBudgets == true
    }
    /// The slot serves through a cluster pair (`DistributedCBv2Engine`): the
    /// pair-only request behavior keys on this, never on the request.
    nonisolated let servesDistributedPair: Bool
    /// Whether the slot's engine participates in tracked native shutdown.
    nonisolated let tracksNativeShutdown: Bool
    /// The slot's engine runs token constraints (`EngineV2.acceptsTokenConstraints`):
    /// an untracked `EngineV2`, or a native-tracked one whose contract
    /// qualifies them. False for every other engine, a cluster pair included.
    nonisolated let acceptsTokenConstraints: Bool
    var engine: any CBv2Engine {
        guard let ownedEngine else {
            preconditionFailure("EngineV2Bridge engine accessed after shutdown")
        }
        return ownedEngine
    }
    func capacitySnapshot() -> CBv2CapacitySnapshot {
        ownedEngine?.capacity()
            ?? CBv2CapacitySnapshot(
                activeRequests: 0,
                waitingRequests: 0,
                kvBytesInUse: 0,
                kvBytesCapacity: 0,
                kvBytesBackendCapacity: 0,
                kvBytesReserved: 0,
                activeTokens: 0,
                stepsExecuted: wedgeMonitor.lastStepsSample)
    }
    public let modelId: String
    /// Native block engines report generation from completed prefill, including
    /// their first block; ordinary AR/MTP timing remains unchanged.
    let usesNativeBlockTiming: Bool
    /// A cluster's engine reports each prompt only when its request ends, once
    /// the ranks report what they restored; its prompt receipt is frozen at
    /// the first committed token (`EnginePrefillReceipt.freezeAtFirstToken`).
    let promptReportedAtFinish: Bool
    /// Actual serving backend. Contiguous requests reserve worst-case bytes
    /// through the shared budget; paged engines own native process-ledger
    /// charges. Segmented paged storage follows runtime grant changes; only
    /// explicit fixed-reference pools clamp grants to physical capacity.
    public let kvBackendKind: EngineV2KVBackendKind
    public nonisolated let kvQuantization: EngineV2KVQuantizationSelection
    public nonisolated let kvCheckpointQuantization: EngineV2KVQuantizationSelection
    /// Observed pool geometry from backend preparation, never a default guess.
    public let pagedPageSize: Int?
    /// Construction-time fallback reason, retained for heartbeat reporting.
    /// Admission and resizing depend on the actual kvBackendKind only.
    public let kvBackendFallbackReason: String?
    /// Optional distributed first-token budget policy for the staged cluster
    /// engine path; nil on every ordinary local engine. A distributed submit
    /// narrows the origin-anchored deadline context through it without
    /// granting a fresh budget.
    let distributedFirstTokenBudgetPolicy: DistributedFirstTokenBudgetPolicy?
    /// `kvBackendFallbackReason` already clamped to the heartbeat budget.
    /// Stored rather than recomputed because the reason is fixed at
    /// construction while the heartbeat rebuilds every slot's capacity every
    /// few seconds, and the clamp costs two O(n) grapheme walks
    /// (`String.count`, then `prefix`) that would otherwise run per slot per
    /// tick for a value that cannot have changed.
    let clampedKVBackendFallbackReason: String?
    let tokenizer: TokenizerHandle
    /// Resolved stop-token set (model EOS ∪ tokenizer EOS ∪ extra EOS
    /// tokens) — `buildStopTokenIds` semantics, computed ONCE at bridge
    /// construction so B=1 and batched behavior stay identical.
    let stopTokenIds: Set<Int>
    /// Where client stop strings apply (`ModelEOSPolicy.stopStringScope`)
    /// unless a request brings its own; nil matches the whole generated text.
    let stopStringScope: CBv2StopStringScope?
    /// Artifact sampling defaults resolved once at construction
    /// (`EngineV2SamplingDefaults.resolve`); `.legacy` for every family
    /// that has not been admitted.
    let samplingDefaults: EngineV2SamplingDefaults
    let defaultMaxTokens: Int
    /// The context an omitted `max_tokens` is cut to fit after the prompt: the
    /// smaller of the advertised context and the limit the slot was built with
    /// (`defaultMaxTokensContextLimit`: a cluster pair's context, or a single
    /// Mac slot's model window); nil when neither is known.
    nonisolated let defaultOutputContextLimit: Int?
    /// The window a single Mac slot holds every request to: its advertised
    /// context, else its model's own (from its config), the smaller when it has
    /// both. A `max_tokens` past what the prompt leaves is cut to fit
    /// (`outputTokens(requested:promptTokens:)`), and only a prompt that leaves
    /// no room is refused, naming the window. Nil on a pair, which cuts to the
    /// limits its mode serves (`pairServedLimits`; `pairOwnerLimits` for the
    /// owner's request), and on a slot that knows
    /// no window.
    nonisolated let modelWindowTokens: Int?
    /// The model's logits width (its checkpoint's `vocab_size`) where the
    /// loader knows it; nil otherwise. A grammar whose free masks admit every
    /// id runs only when this equals its vocabulary (`GPTOSSAutoToolGrammar`).
    nonisolated let logitsWidth: Int?
    /// Exclusive bound on prompt token ids: the model's smallest directly
    /// indexed token table (`EngineV2TokenIDBounds`), never above `Int32`.
    nonisolated let tokenIDLimit: Int
    /// A cluster pair's output limit and context, as its mode serves them
    /// (`DistributedResidentExecutionProfile.served`): a `max_tokens` past
    /// either is cut to fit, as on one Mac; only a prompt that leaves no room
    /// is refused, by the pair's engine, naming the context. Nil on one Mac.
    nonisolated let pairServedLimits: (outputTokens: Int, contextTokens: Int)?
    /// The same for the owner's request on the pair's own API
    /// (`DistributedResidentExecutionProfile.ownerServed`). Nil on one Mac.
    nonisolated let pairOwnerLimits: (outputTokens: Int, contextTokens: Int)?
    let maxConcurrentRequests: Int
    nonisolated let performanceProfile: ServingPerformanceProfile?
    nonisolated let deadlineProfile: DeadlinePerformanceProfile?
    var deadlinePostureMonitoring: DeadlinePostureLease?
    public nonisolated let deadlineRuntimeConfiguration: DeadlineRuntimeConfiguration?
    nonisolated let promptWorkIdentity: PromptWorkIdentity?
    let unqualifiedMaxConcurrentRequests: Int
    nonisolated let serviceBudget: WholeMacServiceBudget?
    nonisolated let visionFeatureCache: VisionFeatureCache
    let serviceOwnerPrefix = UUID().uuidString
    /// Operational control for atomic first-token deadline admission.
    /// Parsed once per bridge so runtime behavior cannot change mid-request.
    let prefillDeadlineMode: PrefillDeadlineMode
    /// Whether the configured scheduler posture can produce the bounded,
    /// authoritative first-token projection required by atomic admission.
    /// Production enables this only for serialized partial prefill (cap 1).
    /// Explicit cap 0/unlimited therefore keeps serving through ordinary
    /// submission while the hard absolute-expiry checks remain authoritative.
    let prefillDeadlineProjectionEnabled: Bool
    /// Resolved `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS` cap the engine was built
    /// with (nil = unlimited). Reported per request as the profiler's
    /// `partial_prefill_cap`; never consulted for any decision here.
    let partialPrefillCap: Int?
    /// Per-token KV byte cost for bytes→tokens capacity derivation
    /// (0 = unknown; capacity then falls back to the engine's token counts).
    /// This is the resolved native serving rate. Ordinary CBv2 slots price the
    /// observed native per-layer K/V types
    /// (`EngineV2SlotFactory.slotKVBytesPerToken`). Heartbeats and
    /// process-wide reservations use the same value so neither can overstate
    /// capacity.
    let kvBytesPerToken: Int
    /// Peak request-owned residency outside attention KV (Qwen recurrent
    /// committed + transactional conv/SSM generations). Zero preserves the
    /// historical attention-only charge.
    let fixedRequestBytes: Int
    /// Immutable watermark passed to the ordinary SDK engine's admission config.
    /// nil is unknown, not the default: prospective grants must then fail closed.
    let admissionWatermarkFraction: Double?
    /// Assistant-cache allocation geometry. The per-token rate includes target
    /// KV and assistant logical rows; these fields account for the assistant's
    /// block-rounded physical allocation and staged proposal high-water mark.
    let auxiliaryBytesPerToken: Int
    let auxiliaryTokenGranularity: Int
    let auxiliaryTokenAllocationPadding: Int
    /// What the engine's admission charges beyond `kvBytesPerToken` for a
    /// model with target auxiliary buffers (Qwen4's QSA indexer envelope and
    /// its MTP state's partitioned envelope); `.zero` for a model without any.
    /// The heartbeat prices it with `TruthfulAuxBudget` on.
    nonisolated let targetAuxiliaryCharge: TargetAuxiliaryCharge
    /// Process-wide KV reservation ledger shared by every EngineV2 slot.
    /// When set (production), each v2 submission must RESERVE its worst-case
    /// KV footprint here BEFORE it is handed to the engine — the reservation
    /// both GATES v2 admission against the process-wide unified-memory cap
    /// (the engine's private byte ledger only knows its own slot; with
    /// another slot's live KV already reserved, this shared pool is the only
    /// gate that sees the whole process) and is the accounting entry the
    /// model-load gate subtracts. nil in unit
    /// tests ⇒ no shared gating/accounting.
    let kvBudget: GlobalKVCacheBudget?
    /// Encrypted SSD offload tier (v0.7.5, default for CBv2-supported models
    /// when Secure Enclave KEK construction succeeds):
    /// the SAME instance handed to the engine as its `CBv2PrefixCache`.
    /// The bridge holds it for the pre-submit staging hook (read-through
    /// adoption: probe index → reserve staging bytes → read+decrypt off
    /// the engine threads → seed the staging map so the engine's
    /// synchronous `lookup()` hits), the per-request release backstop
    /// (`completeStaging`), and shutdown. nil means caching is disabled or
    /// SSD initialization was unavailable.
    nonisolated let ssdPrefixCache: SSDPrefixCache?
    nonisolated let ssdHybridCheckpointStore: SSDHybridCheckpointStore?
    nonisolated var durablePrefixCacheEvidenceSource: (any DurablePrefixCacheEvidenceSource)? {
        if let ssdHybridCheckpointStore { return ssdHybridCheckpointStore }
        return ssdPrefixCache
    }
    nonisolated var prefixCacheFallbackTier: PrefixCacheTier {
        ssdPrefixCache != nil || ssdHybridCheckpointStore != nil ? .ssd : .memory
    }
    nonisolated let prefixCacheBaseStatus: PrefixCacheModelStatus
    /// Typed reason the slot's SSD store was refused; local `/metrics` only.
    nonisolated let prefixCacheConstructionFailure: SSDPrefixCacheConstructionFailure?
    nonisolated let prefixCacheEvidenceSequencer: PrefixCacheEvidenceSequencer?
    nonisolated let residentPrefixCacheEvidence: ResidentPrefixCacheEvidence?
    nonisolated let residentPrefixCacheEvidenceSequencer: PrefixCacheEvidenceSequencer?
    /// Periodic prefix-cache stats logger (v2 analog of the legacy
    /// checkpoint-tier logger). Started by the slot factory when an active
    /// cache exists; cancelled in `shutdown()`.
    var prefixCacheStatsTask: Task<Void, Never>?
    let prefixCacheTelemetry = SSDPrefixCacheTelemetryBox()
    var pagedStorageTelemetry = PagedStorageTelemetryAdapter()
    /// Periodic content-free per-slot POSTURE sampler: the MTP metrics log
    /// plus the `engine_v2_slot_posture` telemetry event that produces the
    /// v0.8.0 MTP and paged-pool fields. Runs for every slot, MTP or not —
    /// see `configureMTPStatus`. Cancelled by `shutdown()`.
    var slotPostureTask: Task<Void, Never>?
    var slotPostureClosed = false
    /// A Qwen4-35B-A3B slot's standing wired residency
    /// (`DARKBLOOM_QWEN4_WIRED_RESIDENCY`), held from publication until
    /// `shutdown()`; nil when off. Acceleration only.
    var qwen4WiredResidency: GLM5NextWiredResidency?
    /// The engine's idle residency heartbeat while `qwen4WiredResidency` is
    /// held (`DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS`); nil when none runs.
    var qwen4ResidencyHeartbeat: Duration?
    /// Active idle Metal residency heartbeat on this bridge (universal
    /// `DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT` or `qwen4ResidencyHeartbeat`); nil
    /// when off, native-shutdown-tracked, or stopped on shutdown.
    var idleResidencyHeartbeat: Duration?
    /// True while an active Autopilot swap or model load temporarily pauses
    /// this slot's idle residency heartbeat so macOS can cleanly reclaim victim
    /// Metal pages without keepalive command buffers holding residency sets.
    var idleResidencyHeartbeatPaused = false
    /// Lock-protected counter of requests in post-terminal retirement
    /// (`nativeRetirement.wait()` through `releaseServiceAllowance` and
    /// `kvBudget.release`). Checked synchronously (`nonisolated`) by
    /// `ProviderLoop.autopilotBusyReasons()` so `.28`'s default-ON
    /// `terminalBeforePublication` never races an immediate Autopilot
    /// `availableMemoryGb()` check or aborts an in-flight checkpoint write.
    nonisolated let pendingPublicationRetirements = EngineV2PendingPublicationRetirements()
    nonisolated var hasPendingPublicationRetirement: Bool {
        pendingPublicationRetirements.hasPending
    }
    /// A Qwen4-35B-A3B slot's network ceiling (`Qwen4NetworkPolicy`): the
    /// heartbeat's `max_concurrency` never exceeds it. Nil for every other
    /// model type and on a Mac that does not qualify.
    var qwen4NetworkCeiling: Qwen4NetworkPolicy.Ceiling?

    func adoptQwen4NetworkCeiling(_ ceiling: Qwen4NetworkPolicy.Ceiling?) {
        qwen4NetworkCeiling = ceiling
    }
    var mtpActivationStatus = MTPActivationStatus.disabled(
        .configDisabled, configured: false)
    /// Debug-only per-request MTP counts (`MTPRequestReceipt`); records
    /// nothing unless `DARKBLOOM_DEBUG_MTP_RECEIPTS=1`.
    var mtpRequestReceipts = MTPRequestReceiptRing.fromEnvironment()
    /// Injectable telemetry sink (tests); nil ⇒ `TelemetryClient.shared`.
    let emitTelemetry: (@Sendable (TelemetryEvent) -> Void)?
    /// Immutable request-envelope limit for this loaded candidate. Listing and
    /// admission share it; prefix hits never permit a larger prompt/output sum.
    nonisolated let advertisedContextTokens: Int?
    /// Non-nil when this slot prefills the next turn's known prefix after a
    /// reply (`EngineV2Factory.turnContinuationKey`).
    nonisolated let turnContinuationCells: TurnContinuationCells?

    // MARK: - Per-request bookkeeping

    struct ActiveRequestState {
        let promptTokens: Int
        let maxTokens: Int
        var completionTokens: Int = 0
        var submittedAt: ContinuousClock.Instant
        var firstTokenAt: ContinuousClock.Instant?
        var firstEmissionTokens: Int = 0
        /// Profiler accumulator (coordinator requests only). Written at
        /// first token, cancel, and finish — never per token.
        var profile: RequestProfileBuilder? = nil
        var prefillReceipt: EnginePrefillReceipt? = nil
        /// A Darkbloom request's coordinator id (`MeFirstDarkbloomRequest`); nil for every other request.
        var darkbloomRequestId: String? = nil
        var isLocalRequest = false
        /// Its engine admission priority (`EngineAdmissionPriority`): 0 but for a loop exit's continuation.
        var priority: Int = 0
    }

    var active: [String: ActiveRequestState] = [:]
    /// Profiler: Σ `promptTokens` of requests inside `submitTokenized`
    /// (validated but not yet returned from engine submission). Heartbeat
    /// `telemetry.queued_prefill_tokens`; per-request
    /// `queued_prefill_tokens_at_admit` reports the OTHER requests' share.
    var queuedPrefillTokens = 0
    /// Actual completed-prompt work, attributed at engine prompt completion.
    /// Later cancellation does not erase work already performed.
    var prefillTokensTotal: Int64 = 0
    /// IDs that have passed bridge validation but have not yet completed
    /// engine admission. Atomic deadline submission suspends this actor; this
    /// guard prevents a reentrant duplicate from acquiring resources or
    /// reaching the engine during that suspension.
    var pendingSubmissionIDs: Set<String> = []
    /// Provider cancellations that arrive while atomic engine admission has
    /// suspended this actor. The marker survives an early engine-cancel miss
    /// and is consumed only after pre-submit cleanup or queue acknowledgement.
    var pendingCancellationIDs: Set<String> = []
    /// Rows about to give back their serving slot: a cancelled row, which the
    /// engine drops at its next step, and a finished row whose client has its
    /// terminal before the engine retires it. Their pumps release the slot and
    /// its KV after that (`EngineV2Bridge+Events`). A capacity refusal
    /// meanwhile waits for one (`waitForRetiringRowRelease`). Each leaves when
    /// its pump has ended (`clearPumpTask`), or at its release if it has none.
    var rowsAwaitingRelease: Set<String> = []
    /// `CancelledRowAdmissionWait.current`, per bridge so a test can turn it off.
    var waitsForCancelledRows = CancelledRowAdmissionWait.current
    /// Profiler identity for submissions that are pending engine admission
    /// (between `pendingSubmissionIDs.insert` and the row landing in
    /// `active`). A coordinator cancel arrives under the coordinator id and
    /// is matched by profile identity; without this map a cancel that lands
    /// while `engine.submit` is suspended would be invisible to the
    /// `tokens_after_cancel` snapshot. Removed wherever the pending id is.
    var pendingProfiles: [String: RequestProfileBuilder] = [:]
    #if DEBUG
    /// TEST SEAM (debug builds only): awaited once right after the pending id
    /// is registered so a test can interleave a cancel with a suspended
    /// submission. nil unless a test installed it (no suspension).
    var _testPreSubmitGate: (@Sendable () async -> Void)?
    /// TEST SEAM (debug builds only): awaited once after a request passes the
    /// fairness gate and before it registers pending or takes a service allowance.
    var _testAfterSchedulingFairnessAdmission: (@Sendable () async -> Void)?
    #endif
    /// Engine identities reserved across async atomic admission. Provider
    /// request IDs are distinct: two concurrent deterministic seeded requests
    /// can have different provider IDs but derive the same engine ID.
    var pendingEngineIDs: Set<CBv2RequestID> = []
    /// Provider request-id → engine request-id, for `cancel`.
    var idMap: [String: CBv2RequestID] = [:]
    /// Monotonic engine-id counter for every request without a seed-derived
    /// id. Lives in the low half of the id space (derived ids are TAGGED with
    /// bit 63 set — see `stableSeededRawId`), so the two families cannot collide:
    /// reaching 2^63 monotonic ids is unattainable at any real submit rate.
    var nextRawId: UInt64 = 1
    /// Receipt correlation is submission-unique even when the seeded sampler
    /// identity is intentionally stable across sequential identical requests.
    /// This counter is a separate namespace: advancing it must never perturb
    /// engine idMap/cancellation or sampler reproducibility.
    var nextPrefixCacheReceiptRawId: UInt64 = 1
    var prefixCacheHitTelemetrySeen: UInt64 = 0
    var prefixCacheFallbackTelemetrySeen: UInt64 = 0
    /// Live per-request pump tasks, so `shutdown()` can cancel any that
    /// outlive the engine drain (defense against a leaked stream). Keyed by
    /// the (normalized) provider request-id; each entry removes itself when
    /// its pump returns (`clearPumpTask`).
    ///
    /// BOUNDED WITHOUT A LOCAL LIMIT: a pump task exists only for an
    /// engine-ACCEPTED request (created strictly after `engine.submit`
    /// returned) and self-clears on its terminal, and the engine's own
    /// admission bounds accepted-but-unfinished requests — `EngineV2.submit`
    /// throws `capacityExhausted` once the waiting queue is full
    /// (`gauges.beginSubmit(maxWaiting:)`, `CBv2SchedulerConfig.maxWaiting`,
    /// default 64) on top of the running-row cap (`maxConcurrentRequests`,
    /// production 4). So `pumpTasks.count ≤ maxConcurrent + maxWaiting`
    /// (≈ 68 in production) by construction; the shared KV-budget gate in
    /// `submitTokenized` bounds it further under memory pressure. A separate
    /// bridge-side limit would just shadow the engine's admission with a
    /// second constant to keep in sync.
    var pumpTasks: [String: Task<Void, Never>] = [:]
    /// Callers waiting until no request holds this slot (`awaitRequestsReleased`).
    var requestReleaseWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// How long `awaitRequestsReleased` waits at most.
    var requestReleaseWaitBound: Duration = ModelCalibrationPolicy.shapeWarmupSettle
    /// How often a request watched while it has no first token looks whether it still waits in the engine's queue
    /// (`EngineV2Bridge+QueueState.swift`): the owner's request under me first (`EngineV2Bridge+OwnerWait.swift`), and
    /// a local request whose head is held (`EngineV2Bridge+HeadHold.swift`), whose looks start 1 ms apart and grow to
    /// this.
    var queuePollInterval: Duration = .milliseconds(250)
    /// Local requests (streamed ones, and the owner's) whose response head waits for the engine to admit them, each
    /// still waiting or refused for this Mac's memory (`EngineV2Bridge+HeadHold.swift`).
    var heldHeads: [String: HeldHead] = [:]
    /// `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE` (`LocalHeadHoldWake`): a held head's wait between looks also ends at the
    /// request's first token or its end. Read at construction.
    var headHoldWakes = LocalHeadHoldWake.isEnabled()
    /// The held heads waiting between looks, woken by `wakeHeadHold` when `headHoldWakes` is on.
    var headHoldWakers: [String: CheckedContinuation<Void, Never>] = [:]
    /// `DARKBLOOM_PROVIDER_SCHED_FAIRNESS` (`ProviderSchedulingFairness`): nil when off. When on, shapes ordinary
    /// request submission into short/standard bypass and a bounded FIFO long-prefill lane. Read at construction.
    var schedulingFairness: ProviderSchedulingFairness.Controller? =
        ProviderSchedulingFairness.Controller(environment: ProcessInfo.processInfo.environment)
    /// Ordinary requests parked at the fairness gate, keyed by normalized bridge request id.
    var schedulingFairnessWaiters: [String: CheckedContinuation<Void, Error>] = [:]
    var schedulingFairnessWaitingIDs: Set<String> = []
    /// Long-prefill ids admitted or promoted through the fairness gate before they register as pending/active.
    /// Cancel, the duplicate guard, shutdown, fence and `requestsReleased` observe them in that reentrancy window.
    var schedulingFairnessPromotedIDs: Set<String> = []
    /// Task-local marker for `ProviderLoop.runClusterPairWarmup`'s canary; request-id prefixes do not bypass.
    @TaskLocal static var pairWarmupSubmission = false
    /// The owner's requests waiting for the memory requests already running hold (`EngineV2Bridge+OwnerMemoryWait.swift`).
    var ownerMemoryWaiters = OwnerMemoryQueue()

    /// Upper bound on a caller-supplied request-id we will use verbatim.
    /// Coordinator/provider ids are short (`req-<uuid-prefix>` or a
    /// coordinator UUID); anything longer is malformed and is replaced with a
    /// fresh generated id rather than used as a dictionary key / cancel
    /// correlation handle.
    static let maxRequestIdLength = 256

    // MARK: - Health / telemetry state

    /// Heartbeat health is sampled from the engine's monotonic step counter.
    var wedgeMonitor = WedgeMonitor()
    var measurementActivity = EngineMeasurementActivity()
    var performanceUpdates: EnginePerformanceUpdates?
    var performanceMeasurements = EnginePerformanceMeasurements()
    var prefillEvidenceRecovery = PrefillEvidenceRecovery()
    var modelCalibration = ModelCalibrationState()
    let calibrationPosturePermitsWork: @Sendable () -> Bool
    /// Low Power Mode and the thermal state, read when admission and the
    /// reported width ask (`EngineV2Bridge+ServiceAllowance`).
    let servingPosture: @Sendable () -> (lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState)
    var prefillRequestsTotal: Int64 = 0
    var generatedTokensTotal: Int64 = 0
    var generationRequestsTotal: Int64 = 0
    var observedDecodeTpsEwma: Double = 0
    var ewmaInitialized = false
    /// A counted sample (calibration, or `minimumPublishedDecodeTokens` or
    /// more) has moved `observedDecodeTpsEwma` since it last restarted.
    var decodeEwmaCounted = false
    /// The published decode rate (`updatePublishedDecodeTps`) and the newest
    /// sample behind it.
    var publishedDecodeTps: Double = 0
    var publishedDecodeInitialized = false
    var publishedDecodeAt: ContinuousClock.Instant?
    /// Decode step of the requests behind `observedDecodeTpsEwma`, smoothed
    /// and reset with it. Deadline admission uses it to charge decode per
    /// batch step instead of per row.
    var observedDecodeStep = MeasuredDecodeStep()
    /// `DeadlineAdmissionFixes`, resolved once per bridge.
    let admissionFixes: Bool
    /// `DeadlineRefusalProbe`, resolved once per bridge.
    let refusalProbe: Bool
    /// `ContendedPrefillAdmission`, resolved once per bridge.
    let contendedPrefillAdmission: Bool
    /// `DeadlineRateFloor`, resolved once per bridge.
    let deadlineRateFloor: Bool
    /// Whether this bridge keeps `DeadlineRateFloor`'s own reference in the
    /// provider's folder: true only for serving slots built by the slot factory.
    let deadlineRateFloorPersistent: Bool
    #if DEBUG
    /// Tests only, compiled out of release builds: where `DeadlineRateFloor`
    /// reads and records references. Nil is the process's own
    /// (`DeadlineRateFloor.Context.shared`). No input reaches it; the switch's
    /// only runtime input is `DARKBLOOM_TTFT_RATE_FLOOR`.
    var deadlineRateFloorContextOverride: DeadlineRateFloor.Context?
    #endif
    /// `NativePrefillEvidence`, resolved once per bridge.
    let nativePrefillEvidence: Bool
    /// `ShortColdPrefillFilter`, resolved once per bridge.
    let shortColdPrefillFilter: Bool
    /// Whether the Mac draws from AC power now. The refusal streak's probe is
    /// optional work, so unlike the startup calibration it never runs on battery.
    let evidenceProbeOnACPower: @Sendable () -> Bool
    /// `SSDPrefixCachePolicy.terminalBeforePublication`, resolved once per bridge.
    let terminalBeforeCheckpointPublication: Bool
    /// Cold-prefill throughput from completed prompt computation, independent
    /// of answer success. Engine timings exclude queueing and output delivery;
    /// cache-reuse samples remain in their separate workload buckets.
    var observedPrefillTpsEwma: Double = 0
    var prefillEwmaInitialized = false
    /// Queue- and decode-excluded cold-prefill service-rate EWMA used ONLY by
    /// atomic scheduler deadline projection. A sample is eligible only when
    /// no other request of any phase is active or pending at its exact submit
    /// boundary. Mixed decode work is priced separately; it must never be
    /// hidden inside this prefill denominator.
    var isolatedPrefillTpsEwma: Double = 0
    var isolatedPrefillEwmaInitialized = false
    /// Latest published calibration-cell isolated rate: measured idle at
    /// nominal posture with caching off. Anchors admission's isolated rate.
    var calibratedIsolatedPrefillTps: Double?
    /// Newest calibration cell or long-prompt sample that moved the isolated
    /// EWMA under `NativePrefillEvidence`; it dates the evidence.
    var nativeRateEvidenceAt: ContinuousClock.Instant?
    /// Deadline refusals since the last admission that stale isolated prefill
    /// evidence explains. A full streak re-runs the idle calibration probe.
    var deadlineRefusalStreak = DeadlineRefusalStreak()
    /// Prompt samples faster than this are dropped, calibration cells
    /// included. Equal to the coordinator's bound on published prefill rates.
    /// Tests of toy-weight models, which prefill near it, remove it, so
    /// whether a sample counts does not depend on the runner's GPU speed.
    var prefillRateCeiling = EngineV2Bridge.maxPlausiblePrefillTps
    var nativeMediaPrefillRates = NativeMediaPrefillRates()
    var nativeMediaBootstrapRequestID: String?
    var nativeMediaLearnedRequestIDs: Set<String> = []
    var nextNativeMediaBootstrapAt: ContinuousClock.Instant?
    /// Cold-start model load time (ms) for this slot, recorded by
    /// `ProviderLoop.ensureModelLoaded` once the load completes (the
    /// bridge exists before the load finishes, so this arrives post-init).
    /// Reported per-slot as `model_load_time_ms`.
    var modelLoadTimeMs: Int64 = 0
    /// Last wedge verdict emitted, for transition-edge telemetry.
    var lastWedgeSuspectedEmitted = false
    /// Requests answered before their checkpoint publication that have not
    /// retired yet, by request ID, with the instant of their answer.
    var answeredUnretired: [String: ContinuousClock.Instant] = [:]
    /// Last overdue verdict emitted for them, for transition-edge telemetry.
    var lastAnsweredUnretiredOverdueEmitted = false
    /// True while a wedge-recovery rebuild is in flight for this slot
    /// (`ProviderLoop+EngineV2Liveness`). The heartbeat then reports
    /// slot state "reloading" — the legacy `isReloadingForRecovery`
    /// semantic — so the coordinator deroutes the model for the whole
    /// window instead of seeing "crashed" flap or a healthy-looking slot.
    /// Set on the OLD bridge being drained; the recovered slot's fresh
    /// bridge starts clean.
    var recoveryReloading = false
    /// Last requested total grant. Hybrid caches carve it inside the engine;
    /// retain the total for exact rollback. Fixed-reference paged pools also
    /// use it to report resize shortfall. nil before the first re-slice.
    var lastRequestedKVBytesCapacity: Int?
    /// Service-allowance refusals made because the requested grant is below
    /// `UnifiedMemoryCap.minimumLoadKVBytes` (`grantBelowMinimumKV`).
    var subFloorRefusals = 0
    /// Last shortfall shape published to telemetry, so the clamp signal is
    /// emitted on CHANGE only — the re-slicer fires on every load and unload
    /// of every co-resident model, and an unchanged residue is not news.
    var lastPagedShortfallEmitted: PagedPoolResizeShortfall?

    public init(
        engine: any CBv2Engine,
        modelId: String,
        tokenizer: TokenizerHandle,
        eosTokenIds: Set<Int>,
        extraEOSTokens: [String] = [],
        stopStringScope: CBv2StopStringScope? = nil,
        samplingDefaults: EngineV2SamplingDefaults = .legacy,
        defaultMaxTokens: Int = 4096,
        defaultMaxTokensContextLimit: Int? = nil,
        maxConcurrentRequests: Int = 4,
        performanceProfile: ServingPerformanceProfile? = nil,
        deadlineProfile: DeadlinePerformanceProfile? = nil,
        deadlineRuntimeConfiguration: DeadlineRuntimeConfiguration? = nil,
        promptWorkIdentity: PromptWorkIdentity? = nil,
        deadlineRateFloorPersistent: Bool = false,
        unqualifiedMaxConcurrentRequests: Int? = nil,
        prefillDeadlineMode: PrefillDeadlineMode = PrefillDeadlineMode.resolve(),
        prefillDeadlineProjectionEnabled: Bool = true,
        partialPrefillCap: Int? = nil,
        kvBytesPerToken: Int = 0,
        fixedRequestBytes: Int = 0,
        admissionWatermarkFraction: Double? = nil,
        auxiliaryBytesPerToken: Int = 0,
        auxiliaryTokenGranularity: Int = 1,
        auxiliaryTokenAllocationPadding: Int = 0,
        targetAuxiliaryCharge: TargetAuxiliaryCharge = .zero,
        kvBudget: GlobalKVCacheBudget? = nil,
        ssdPrefixCache: SSDPrefixCache? = nil,
        ssdHybridCheckpointStore: SSDHybridCheckpointStore? = nil,
        residentPrefixCacheEvidence: ResidentPrefixCacheEvidence? = nil,
        prefixCacheStatus: PrefixCacheModelStatus? = nil,
        prefixCacheConstructionFailure: SSDPrefixCacheConstructionFailure? = nil,
        kvBackendKind: EngineV2KVBackendKind = .contiguous,
        kvQuantization: EngineV2KVQuantizationSelection = .native,
        kvCheckpointQuantization: EngineV2KVQuantizationSelection = .native,
        pagedPageSize: Int? = nil,
        kvBackendFallbackReason: String? = nil,
        advertisedContextTokens: Int? = nil,
        distributedFirstTokenBudgetPolicy: DistributedFirstTokenBudgetPolicy? = nil,
        draftMiMoImageConfiguration: Data? = nil,
        clusterGLMImageConfiguration: Data? = nil,
        clusterGLMMediaIngress: DistributedGLMMediaIngress? = nil,
        clusterQwenMediaIngress: DistributedQwenMediaIngress? = nil,
        clusterQwenMediaHostBudget: GlobalKVCacheBudget? = nil,
        calibrationPosturePermitsWork: @escaping @Sendable () -> Bool = {
            !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState == .nominal
        },
        servingPosture: @escaping @Sendable () -> (lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) = {
            (ProcessInfo.processInfo.isLowPowerModeEnabled, ProcessInfo.processInfo.thermalState)
        },
        admissionFixes: Bool? = nil,
        refusalProbe: Bool? = nil,
        contendedPrefillAdmission: Bool? = nil,
        deadlineRateFloor: Bool? = nil,
        nativePrefillEvidence: Bool? = nil,
        shortColdPrefillFilter: Bool? = nil,
        evidenceProbeOnACPower: (@Sendable () -> Bool)? = nil,
        terminalBeforeCheckpointPublication: Bool? = nil,
        turnContinuationCells: TurnContinuationCells? = nil,
        glm5NextNativeOwner: GLM5NextNativeOperationOwner? = nil,
        logitsWidth: Int? = nil,
        tokenTableRowCount: Int? = nil,
        emitTelemetry: (@Sendable (TelemetryEvent) -> Void)? = nil
    ) {
        self.logitsWidth = logitsWidth
        self.tokenIDLimit = CBv2TokenIDBounds.limit(rowCounts: tokenTableRowCount.map { [$0] } ?? [])
        self.draftMiMoImageConfiguration = draftMiMoImageConfiguration
        self.clusterGLMImageConfiguration = clusterGLMImageConfiguration
        self.clusterGLMMediaIngress = clusterGLMMediaIngress
        self.clusterQwenMediaIngress = clusterQwenMediaIngress
        self.clusterQwenMediaHostBudget = clusterQwenMediaHostBudget
        self.ownedEngine = engine
        self.servesDistributedPair = engine is DistributedCBv2Engine
        self.tracksNativeShutdown = (engine as? EngineV2)?.nativeShutdownExecutionContractID != nil
        self.acceptsTokenConstraints = (engine as? EngineV2)?.acceptsTokenConstraints == true
        self.glm5NextNativeOwner = glm5NextNativeOwner
        self.turnContinuationCells = turnContinuationCells
        self.modelId = modelId
        self.calibrationPosturePermitsWork = calibrationPosturePermitsWork
        self.servingPosture = servingPosture
        self.admissionFixes = admissionFixes ?? DeadlineAdmissionFixes.enabled
        self.refusalProbe = refusalProbe ?? DeadlineRefusalProbe.enabled
        self.contendedPrefillAdmission = contendedPrefillAdmission ?? ContendedPrefillAdmission.enabled
        self.deadlineRateFloor = deadlineRateFloor ?? DeadlineRateFloor.enabled
        self.deadlineRateFloorPersistent = deadlineRateFloorPersistent
        self.nativePrefillEvidence = nativePrefillEvidence ?? NativePrefillEvidence.enabled
        self.shortColdPrefillFilter = shortColdPrefillFilter ?? ShortColdPrefillFilter.enabled
        self.evidenceProbeOnACPower = evidenceProbeOnACPower ?? { DeadlinePowerPolicyReader.activeSource() == "ac" }
        self.terminalBeforeCheckpointPublication =
            terminalBeforeCheckpointPublication ?? SSDPrefixCachePolicy.terminalBeforePublication()
        self.usesNativeBlockTiming = engine is CBv2NativeBlockEngine
        self.promptReportedAtFinish = engine is DistributedCBv2Engine
        self.tokenizer = tokenizer
        self.kvBackendKind = kvBackendKind
        self.kvQuantization = kvQuantization
        self.pagedPageSize = kvBackendKind == .paged && (pagedPageSize ?? 0) > 0 ? pagedPageSize : nil
        self.kvBackendFallbackReason = kvBackendFallbackReason
        self.distributedFirstTokenBudgetPolicy = distributedFirstTokenBudgetPolicy
        let advertised = Qwen4SupportPolicy.validatedContextTokens(advertisedContextTokens)
            ?? Qwen4SupportPolicy.contextLimit(modelID: modelId)
            ?? performanceProfile?.contextTokensMax
            ?? deadlineProfile?.configuredContextTokens
        self.advertisedContextTokens = advertised
        self.defaultOutputContextLimit = advertised.map { min($0, defaultMaxTokensContextLimit ?? $0) }
            ?? defaultMaxTokensContextLimit
        self.modelWindowTokens = engine is DistributedCBv2Engine
            ? nil : defaultOutputContextLimit.flatMap { $0 > 0 ? $0 : nil }
        self.pairServedLimits = (engine as? DistributedCBv2Engine).map {
            ($0.profile.served.outputTokens, $0.profile.served.contextTokens)
        }
        self.pairOwnerLimits = (engine as? DistributedCBv2Engine).map {
            ($0.profile.ownerServed.outputTokens, $0.profile.ownerServed.contextTokens)
        }
        self.clampedKVBackendFallbackReason =
            Self.heartbeatFallbackReason(kvBackendFallbackReason)
        self.stopTokenIds = EngineV2Translation.stopTokenIds(
            eosTokenIds: eosTokenIds,
            tokenizerEOSTokenId: tokenizer.inner.eosTokenId,
            extraEOSTokens: extraEOSTokens,
            convertTokenToId: { [inner = tokenizer.inner] in inner.convertTokenToId($0) }
        )
        self.stopStringScope = stopStringScope
        self.samplingDefaults = samplingDefaults
        self.defaultMaxTokens = defaultMaxTokens
        self.maxConcurrentRequests = maxConcurrentRequests
        self.performanceProfile = performanceProfile
        self.deadlineProfile = deadlineProfile
        self.deadlineRuntimeConfiguration = deadlineRuntimeConfiguration ?? deadlineProfile?.runtimeConfiguration
        self.promptWorkIdentity = promptWorkIdentity
        self.unqualifiedMaxConcurrentRequests = min(maxConcurrentRequests,
            max(1, unqualifiedMaxConcurrentRequests ?? min(maxConcurrentRequests, 8)))
        self.serviceBudget = kvBudget?.serviceBudget
        self.visionFeatureCache = VisionFeatureCache(budget: kvBudget?.visionFeatureCacheBudget)
        self.prefillDeadlineMode = prefillDeadlineMode
        self.prefillDeadlineProjectionEnabled = prefillDeadlineProjectionEnabled
        self.partialPrefillCap = partialPrefillCap
        self.kvBytesPerToken = kvBytesPerToken
        self.fixedRequestBytes = max(0, fixedRequestBytes)
        self.admissionWatermarkFraction = admissionWatermarkFraction
        self.auxiliaryBytesPerToken = max(0, auxiliaryBytesPerToken)
        self.auxiliaryTokenGranularity = max(1, auxiliaryTokenGranularity)
        self.auxiliaryTokenAllocationPadding = max(
            0, auxiliaryTokenAllocationPadding)
        self.targetAuxiliaryCharge = targetAuxiliaryCharge
        self.kvBudget = kvBudget
        self.ssdPrefixCache = ssdPrefixCache
        let completeStore: SSDHybridCheckpointStore?
        if let candidate = ssdHybridCheckpointStore,
            let accepted = (engine as? EngineV2)?.completePrefixCache,
            accepted === candidate
        {
            completeStore = candidate
        } else if let candidate = ssdHybridCheckpointStore,
            let accepted = (engine as? CBv2NativeBlockEngine)?.completeNativePrefixCache,
            accepted === candidate {
            completeStore = candidate
        } else {
            ssdHybridCheckpointStore?.close()
            completeStore = nil
        }
        self.ssdHybridCheckpointStore = completeStore
        self.kvCheckpointQuantization = completeStore == nil ? .native : kvCheckpointQuantization
        let durableSource: (any DurablePrefixCacheEvidenceSource)? =
            completeStore.map { $0 as any DurablePrefixCacheEvidenceSource } ?? ssdPrefixCache
        let cacheRejected = ssdHybridCheckpointStore != nil && completeStore == nil
        let constructionFailure = durableSource == nil ? prefixCacheConstructionFailure : nil
        let baseStatus = cacheRejected ? PrefixCacheModelStatus(
            modelId: modelId, backend: PrefixCacheStatusBackend(kvBackendKind),
            replayStrategy: .unknown, state: .disabled, reason: .unsupportedLayout
        ) : prefixCacheStatus ?? PrefixCacheModelStatus(
            modelId: modelId,
            backend: PrefixCacheStatusBackend(kvBackendKind),
            replayStrategy: .unknown,
            state: durableSource == nil ? .disabled : .pending,
            reason: durableSource == nil ? .unsupportedBackend : .scanPending)
        // A refused store reports its typed cause beside the closed reason.
        self.prefixCacheBaseStatus = PrefixCacheModelStatus(
            modelId: baseStatus.modelId, backend: baseStatus.backend,
            replayStrategy: baseStatus.replayStrategy, state: baseStatus.state,
            reason: baseStatus.reason, detail: baseStatus.detail ?? constructionFailure)
        self.prefixCacheConstructionFailure = constructionFailure
        self.prefixCacheEvidenceSequencer = durableSource.map {
            PrefixCacheEvidenceSequencer(source: $0)
        }
        // A configured bank may be dormant when the SDK selects durable-only
        // lookup. Do not advertise that bank or let a peek suppress SSD staging.
        let live = engine as? EngineV2
        let activeBank = live?.hybridPrefixCache != nil && (live?.completePrefixCache == nil
            || Self.dualTierEligible(modelID: modelId, gpu: MTLCreateSystemDefaultDevice()?.name ?? "",
                environment: ProcessInfo.processInfo.environment))
        // A distributed engine's prefix caches live on its peers; it reports
        // the frontiers both hold, so it may advertise the memory tier too.
        let residentEvidence = engine is DistributedCBv2Engine || activeBank ? residentPrefixCacheEvidence : nil
        self.residentPrefixCacheEvidence = residentEvidence
        self.residentPrefixCacheEvidenceSequencer = residentEvidence.map { evidence in
            PrefixCacheEvidenceSequencer(tier: .memory, capabilityProvider: { [weak evidence] in
                evidence?.capability()
            })
        }
        if let residentEvidence, let liveEngine = engine as? EngineV2 {
            liveEngine.setResidentPrefixPublicationHandler { [weak residentEvidence] receiptID, positions in
                residentEvidence?.publish(receiptID: receiptID, checkpointTokens: positions)
            }
        }
        if let residentEvidence, let distributed = engine as? DistributedCBv2Engine {
            distributed.setResidentPrefixPublicationHandler { [weak residentEvidence] receiptID, positions in
                residentEvidence?.publish(receiptID: receiptID, checkpointTokens: positions)
            }
        }
        if let completeStore, let liveEngine = engine as? EngineV2 {
            liveEngine.setCompletePrefixPublicationHandler { [weak completeStore] receiptID, positions in
                completeStore?.publishReady(requestID: receiptID, positions: positions)
            }
        }
        self.emitTelemetry = emitTelemetry
        performanceMeasurements.keepsNewestObservationTime = self.admissionFixes
    }

    /// Deterministic timing seam for prefill-sampling tests.
    func backdateSubmissionForTesting(requestId: String, byMilliseconds milliseconds: Int64) {
        guard var state = active[requestId] else { return }
        state.submittedAt = state.submittedAt.advanced(by: .milliseconds(-milliseconds))
        active[requestId] = state
    }

    // MARK: - Test seams (internal; reachable via @testable only)

    /// Number of live pump tasks (shutdown-tracking assertions).
    func _testLivePumpCount() -> Int { pumpTasks.count }

    /// Number of bridge submissions currently suspended before admission.
    func _testPendingSubmissionCount() -> Int { pendingSubmissionIDs.count }
    /// Profiler identities still retained for pending submissions (leak check).
    func _testPendingProfileCount() -> Int { pendingProfiles.count }
    #if DEBUG
    // Test-installed only; never emitted to logging/telemetry or built in release.
    var _testNativeTextObserver: (@Sendable (String, String) -> Void)?
    var _testBeforeNativeTerminal: (@Sendable (CBv2Usage) async -> Void)?
    /// Awaited before every native terminal until cleared. Concurrent requests
    /// can finish in one batched step, which a re-armed one-shot gate can miss.
    var _testPersistentBeforeNativeTerminal: (@Sendable (CBv2Usage) async -> Void)?
    var _testOnCancelledSettlementWait: (@Sendable () -> Void)?
    /// One-shot, awaited after a request's stream ended and before its pump
    /// releases its service charge.
    var _testBeforeServiceRelease: (@Sendable () async -> Void)?

    func _testInstallBeforeServiceRelease(_ hook: @escaping @Sendable () async -> Void) {
        _testBeforeServiceRelease = hook
    }

    /// One-shot, awaited after a pump released its service charge and before
    /// it ends (`clearPumpTask`).
    var _testAfterServiceRelease: (@Sendable () async -> Void)?

    func _testInstallAfterServiceRelease(_ hook: @escaping @Sendable () async -> Void) {
        _testAfterServiceRelease = hook
    }

    func _testRequestReleaseWaiterCount() -> Int { requestReleaseWaiters.count }

    func _testSetRequestReleaseWaitBound(_ bound: Duration) { requestReleaseWaitBound = bound }

    func _testInstallPersistentTerminalGate(_ gate: (@Sendable (CBv2Usage) async -> Void)?) {
        _testPersistentBeforeNativeTerminal = gate
    }

    func _testInstallCancelledSettlementHooks(
        beforeNativeTerminal: @escaping @Sendable (CBv2Usage) async -> Void,
        onSettlementWait: @escaping @Sendable () -> Void
    ) {
        _testBeforeNativeTerminal = beforeNativeTerminal
        _testOnCancelledSettlementWait = onSettlementWait
    }

    /// Install a one-shot gate awaited right after the pending id is
    /// registered in `submitTokenized` (see `_testPreSubmitGate`).
    func _testInstallPreSubmitGate(_ gate: @escaping @Sendable () async -> Void) {
        _testPreSubmitGate = gate
    }
    /// Install a one-shot gate awaited right after a request passes the
    /// fairness gate (see `_testAfterSchedulingFairnessAdmission`).
    func _testInstallAfterSchedulingFairnessAdmission(_ gate: @escaping @Sendable () async -> Void) {
        _testAfterSchedulingFairnessAdmission = gate
    }
    /// Seed the isolated cold-prefill EWMA so `firstTokenDeadlineAdmission`
    /// takes the atomic deadline-submit path against a fake engine.
    func _testSeedIsolatedPrefillEwma(_ tokensPerSecond: Double) {
        isolatedPrefillTpsEwma = tokensPerSecond
        isolatedPrefillEwmaInitialized = true
    }
    #endif

    /// Number of deterministic/monotonic engine IDs reserved across admission.
    func _testPendingEngineIDCount() -> Int { pendingEngineIDs.count }

    /// Number of provider request IDs currently mapped to engine generations.
    func _testMappedRequestCount() -> Int { idMap.count }

    /// Queue-excluded service rate consumed by deadline projection.
    func _testIsolatedPrefillTps() -> Double {
        isolatedPrefillEwmaInitialized ? isolatedPrefillTpsEwma : 0
    }

    func _testSubmissionInstant(requestId: String) -> ContinuousClock.Instant? {
        active[requestId]?.submittedAt
    }

    /// Live provider request-ids (live co-residency test cancels by id).
    func _testActiveRequestIds() -> [String] { Array(active.keys) }

    /// Snapshot of internal counters for unit assertions.
    func _testCounters() -> (active: Int, admits: Int, firstTokens: Int) {
        (active.count, wedgeMonitor.admits, wedgeMonitor.firstTokens)
    }

    /// The engine request-id minted for a provider request-id, if active.
    func _testEngineRequestId(for requestId: String) -> CBv2RequestID? {
        idMap[requestId]
    }
}

/// Thread-safe counter of requests in post-terminal retirement
/// (`nativeRetirement.wait()` through `releaseServiceAllowance` and
/// `kvBudget.release`), readable synchronously from `ProviderLoop` without
/// hopping onto the `EngineV2Bridge` actor.
final class EngineV2PendingPublicationRetirements: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var hasPending: Bool {
        lock.withLock { count > 0 }
    }

    func begin() {
        lock.withLock { count += 1 }
    }

    func end() {
        lock.withLock { count = max(0, count - 1) }
    }
}
