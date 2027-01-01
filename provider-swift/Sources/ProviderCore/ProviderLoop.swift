/// ProviderLoop -- the main event loop that ties all subsystems together.
///
/// Owns the CoordinatorClient, per-model EngineV2 bridges, NodeKeyPair, and
/// SecureEnclaveIdentity. Processes coordinator events: inference requests,
/// cancellations, attestation challenges, and connection lifecycle.
///
/// Each inference request spawns its own Task for concurrent processing.
/// EngineV2Runtime coordinates capacity and cancellation across model slots;
/// ProviderLoop owns model loading and lifecycle policy.
/// Responses are encrypted with the consumer's ephemeral public key
/// and streamed back through the coordinator.

import CryptoKit
import Foundation
import ProviderAppAttest
import MLXLMServer
#if canImport(os)
import os
#endif

// MARK: - SendHandle (Sendable wrapper for the coordinator send function)

/// Wraps the coordinator's outbound send function so it can be captured in
/// Tasks and closures that require `Sendable`. The underlying function is
/// thread-safe (it yields into an `AsyncStream.Continuation`) but its type
/// signature from `CoordinatorClient.start()` does not carry `@Sendable`.
public final class SendHandle: @unchecked Sendable {
    private let fn: (OutboundMessage) -> Void
    /// Direct inference-chunk fast path (bypasses the AsyncStream control path).
    /// `nil` for SendHandles built without a wired coordinator (unit/integration
    /// tests), in which case chunks fall back to the control path.
    private let chunkSender: ChunkSender?

    public init(_ fn: @escaping (OutboundMessage) -> Void) {
        self.fn = fn
        self.chunkSender = nil
    }

    /// Wire the direct chunk path alongside the control path. Internal: the
    /// production wiring lives in `ProviderLoop+Serve` (same module); the public
    /// init keeps the existing test/call surface unchanged.
    init(_ fn: @escaping (OutboundMessage) -> Void, chunkSender: ChunkSender?) {
        self.fn = fn
        self.chunkSender = chunkSender
    }

    /// Control-path send (heartbeats, attestation, accepted, complete, errors,
    /// model/prefetch status) through the OutboundRouter → AsyncStream.
    ///
    /// Doubles as the ORDERING BARRIER for the direct path: before a TERMINAL
    /// inference message (`inference_complete` / `inference_error`) goes out the
    /// slower control path, any chunks queued on the direct path are flushed to
    /// the wire first. The coordinator `RemovePending`s on complete, so a
    /// terminal that overtook a chunk would make it drop the chunk's tail.
    public func send(_ message: OutboundMessage) {
        switch message {
        case .inferenceComplete(_, _, let profile, _, _),
            .inferenceError(_, _, let profile):
            if let profile {
                let flushStart = SuspendingClock.now
                chunkSender?.flush()
                profile.markDuration(.flush, start: flushStart)
                // Stamped BEFORE the router yield: the session task may
                // encode (and materialize `wireObject()`) on another thread
                // before `fn` returns, so a post-yield stamp could be lost.
                profile.mark(.terminalSent)
            } else {
                chunkSender?.flush()
            }
        default:
            break
        }
        fn(message)
    }

    /// This handle, with `transform` applied to every message it sends on the
    /// control path; chunks keep the direct path.
    func mappingControlMessages(_ transform: @escaping @Sendable (OutboundMessage) -> OutboundMessage) -> SendHandle {
        let fn = self.fn
        return SendHandle({ fn(transform($0)) }, chunkSender: chunkSender)
    }

    /// Inference-chunk hot path. Encodes + writes the frame directly to the live
    /// NWConnection via the ChunkSender (no actor hop, no AsyncStream, no
    /// cooperative-pool scheduling gap). Falls back to the control path when no
    /// direct sender is wired (tests) or encoding fails.
    public func sendChunk(_ message: OutboundMessage, flushImmediately: Bool = false) {
        if let chunkSender, chunkSender.sendChunk(message, flushImmediately: flushImmediately) {
            return
        }
        fn(message)
    }
}

/// Lock-boxed last kernel memory-pressure level: written on the
/// `MemoryPressureMonitor` dispatch queue, read on the loop actor by the
/// heartbeat capacity producer.
internal final class MemoryPressureLevelBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var level: MemoryPressureLevel = .normal

    var value: MemoryPressureLevel {
        get { lock.withLock { level } }
        set { lock.withLock { level = newValue } }
    }
}

/// Bridges a `SendHandle` to the `PrefetchStatusSink` contract so the prefetch
/// coordinator can emit status without depending on `OutboundMessage`/transport
/// types (keeps it independently testable with a recording sink).
struct SendHandlePrefetchSink: PrefetchStatusSink {
    let send: SendHandle
    func emit(
        modelId: String,
        status: ProviderMessage.PrefetchModelStatus.Status,
        bytesDone: Int64,
        bytesTotal: Int64,
        error: String?
    ) {
        send.send(.prefetchModelStatus(
            modelId: modelId,
            status: status,
            bytesDone: bytesDone,
            bytesTotal: bytesTotal,
            error: error
        ))
    }
}

/// Wraps a `PrefetchStatusSink` and additionally notifies the host on terminal
/// `.failed` statuses. `ProviderLoop` uses this to schedule a bounded-backoff
/// retry when a DESIRED build's background prefetch fails (one transient
/// network/CDN error must not strand the provider on the old build until the
/// next coordinator push — the resume-aware downloader makes a retry cheap).
struct RetryNotifyingPrefetchSink: PrefetchStatusSink {
    let base: any PrefetchStatusSink
    let onFailed: @Sendable (String, String?) -> Void
    func emit(
        modelId: String,
        status: ProviderMessage.PrefetchModelStatus.Status,
        bytesDone: Int64,
        bytesTotal: Int64,
        error: String?
    ) {
        base.emit(modelId: modelId, status: status, bytesDone: bytesDone, bytesTotal: bytesTotal, error: error)
        if status == .failed {
            onFailed(modelId, error)
        }
    }
}

internal final class OneShotBoolContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var cancelled = false

    func install(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(returning: false)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(returning value: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: false)
    }
}

internal enum ProviderLoopError: Error, CustomStringConvertible {
    case binaryHashUnavailable

    var description: String {
        switch self {
        case .binaryHashUnavailable:
            return "provider binary hash could not be computed"
        }
    }
}

// MARK: - ProviderLoop

// Access note: the actor's stored state and many of its methods are declared
// `internal` rather than `private` so this actor can be split by concern across
// the companion `ProviderLoop+*.swift` files in this module (Swift `private` is
// file-scoped). Only members actually reached across that split are widened;
// purely-local members (e.g. `configuredMaxModelSlots`, `bytesPerGiB`,
// `createAttestationSigner`) stay `private`. Behavior is unchanged.
public actor ProviderLoop {
    internal var appAttestShadowClient: AppAttestShadowClient?
    internal let usesAppAttestWorker = AppAttestWorkerSelection.qualificationCandidateEnabled
    internal var appAttestWorkerClient: (any AppAttestWorkerExchangeClient)?
    internal var nativeWorkerQualification: NativeWorkerServeQualification?
    internal var appAttestWorkerRetirement: Task<Bool, Never>?
    internal enum AppAttestWorkerStopReason { case update, shutdown }
    internal var appAttestWorkerStopReason: AppAttestWorkerStopReason?
    internal var appAttestWorkerStopped: Bool { appAttestWorkerStopReason != nil }
    internal var appAttestShadowTask: Task<Void, Never>?
    internal var appAttestShadowGeneration: UInt64 = 0
    /// Last local App Attest observation, published in the daemon state file.
    internal var appAttestLocalStatus: AppAttestLocalStatus?
    /// Watches a stalled DeviceCheck operation until a restart is safe.
    internal var appAttestStallMonitorTask: Task<Void, Never>?
    /// Last logged reason for deferring the stall restart (log on change only).
    internal var appAttestStallLastSkip: AppAttestStallRestartPolicy.SkipReason?
    /// After a stall-restart attempt drained but could not restart, the next
    /// attempt waits until this instant (monotonic; this process only, since a
    /// new process has no stalled call).
    internal var appAttestStallRetryAt: ContinuousClock.Instant?
    /// When a `ready` in this process first answered `is_supported_false` on a
    /// Mac that may restart for it; nil once a later `ready` answers otherwise.
    internal var appAttestUnsupportedSince: Date?
    /// Last write of `AppAttestVerifiedMarker` by this process.
    internal var appAttestVerifiedRecordedAt: Date?
    /// Seam for the launchd boundary: how a restart would reach its new process.
    internal var appAttestRelaunchRoute: @Sendable () -> ProcessLifecycle.RelaunchRoute = { .current() }
    /// Seam for Apple's live `DCAppAttestService.isSupported`.
    internal var appAttestSupportProbe: @Sendable () -> Bool = { AppleAppAttestService.isSupportedNow() }
    /// Seam for the App Attest restart itself (launchd kickstart or exec).
    /// Production relaunches for real; tests replace only this boundary.
    internal typealias AppAttestRestart = @Sendable (ProviderRunMarker.ExitCause, ProcessLifecycle.RelaunchRoute) throws -> Void
    internal var appAttestRestart: AppAttestRestart = { try ProcessLifecycle.restartAfterUpdate(cause: $0, route: $1) }
    /// Seam for the install the App Attest restart leases; nil is the running install.
    internal var appAttestRestartUpdater: SelfUpdater?
    /// Seam for the local entitlement evidence line written at `is_supported_false`.
    internal var appAttestEvidenceLog: @Sendable (_ context: String) -> Void = {
        ProviderProcessRun.logAppAttestEntitlementEvidence(context: $0)
    }
    /// How long a planned stop waits for an attestation already with Apple.
    internal var appAttestStopWaitSeconds = AppAttestShadowClient.outstandingAttestationWaitSeconds
    internal let loopConfig: ProviderLoopConfig
    internal var ordinaryServingModelIDs: Set<String>
    /// The operator's explicit selection: `enabled_models` with the start
    /// selection, then each live switch. Nil when `enabled_models` is empty,
    /// which serves any model the coordinator pushes (`operatorFilterAllows`).
    internal var operatorModelFilter: Set<String>?
    internal var autopilotSuccessorNeedsInventoryRefresh = false
    internal var autopilotInventoryModels: [String: ModelInfo]
    internal let keyPair: NodeKeyPair
    internal let sepKeyManager: SEPEphemeralKeyManager?
    internal let signer: (any AttestationSigner)?
    internal var codeAttestationResumePending = false
    internal var registeredAPNsTokenPresent = false
    internal let attestationBuilder: AttestationBuilder?
    internal let stats: AtomicProviderStats
    internal var usageHistory = ProviderUsageHistory()
    internal let state: ProviderState
    internal let cancellationRegistry: InferenceCancellationRegistry
    internal let kvBudget: GlobalKVCacheBudget
    /// One lifecycle belongs to this real loop owner, not to each load. The
    /// process registry retains native resources independently on failed drain.
    internal let nativeMiMoRegistry: MiMoV26NativeLoadRegistry
    internal var nativeMiMoLifecycle: MiMoV26NativeLifecycle?
    internal var nativeMiMoLifecycleClosed = false
    internal var nativeMiMoLoads: [String: MiMoV26ServingLoad] = [:]
    internal var nativeMiMoCandidates: [String: ModelSlot] = [:]
    internal var nativeMiMoRetiringSizing: [String: SlotSizingSnapshot] = [:]
    internal var nativeMiMoResliceOwners: Set<UUID> = []
    internal var nativeMiMoRetiring: Set<String> = []
    internal var nativeMiMoPendingRetirements: [String: NativeMiMoRetirementProgress] = [:]
    internal var nativeMiMoRetirementTasks: [String: Task<Void, Never>] = [:]
    internal var nativeMiMoRetirementReady: Set<String> = []
    internal var nativeMiMoHostConsumers: [String: [UUID: Task<Void, Never>]] = [:]
    internal var nativeMiMoHostConsumerWatchers: [UUID: Task<Void, Never>] = [:]
    internal var nativeMiMoJoinedServingOwners: Set<UUID> = []
    internal var nativeMiMoJoinedBridgeProgress: [UUID: [Int]] = [:]
    internal var nativeMiMoShutdownIdentities: [UUID: NativeMiMoShutdownIdentity] = [:]
    internal var nativeMiMoConsumerLeases: [String: [UUID: NativeLocalConsumerLease]] = [:]
    internal var nativeMiMoJoinedLeaseRevisions: [UUID: [UUID: UInt64]] = [:]
    internal var nativeMiMoClosedConsumerLeaseIDs: Set<UUID> = []
    /// Builds the managed Nemotron Super owner; tests inject fixtures that
    /// run the same load transaction (`ProviderLoop+NemotronSuper`).
    internal var nemotronSuperSlotLoader = NemotronSuperSlotLoader.pinnedCheckpoint
    /// Runtime-policy environment of the Super load; nil reads the process.
    internal var nemotronSuperEnvironment: [String: String]?
    /// Weights, reservations and banks of Super owners whose native work did
    /// not retire. They stay in the fleet budget and refuse every later Super
    /// load until restart, except that a wedged retirement completing after
    /// its bound releases its owner's share.
    internal var nemotronSuperRetainedWeightBytes: UInt64 = 0
    /// Refusal/hold-only fixture boundary; never supplies a successful native
    /// result, memory estimate, retirement receipt, or replacement model.
    internal var nativeMiMoBoundaryForTesting: (@Sendable (String) async throws -> Void)?
    var processMemoryTelemetrySampler = ProcessMemoryTelemetrySampler()
    /// Phase 3: global disk accountant (process-wide, shared across models).
    internal let powerAssertion: InferencePowerAssertion
    internal let preloadTaskStarted: (@Sendable (String) -> Void)?
    internal let beforeModelLoad: (@Sendable (String) async -> Void)?
    internal var specDecFunnel: SpecDecArtifactFunnel

    /// Per-model inference slots. Each loaded model gets one EngineV2Bridge.
    /// Keyed by model ID.
    internal var modelSlots: [String: ModelSlot] = [:]

    /// ContinuousBatchingV2 bridge registry consulted by capacity and
    /// cancellation hooks. It is the sole inference-engine registry in v0.7.5.
    /// Defaults to the process-global instance; tests inject an isolated one.
    internal var engineV2Runtime: EngineV2Runtime = .shared

    /// Test seam: replaces `ensureModelLoaded` for the hot-swap
    /// transactional rollback so tests can verify restoration order and
    /// eviction-disabled identity without loading weights. nil in production.
    internal var hotSwapRestoreForTesting: (@Sendable (String, Bool) async throws -> Void)?
    /// Test seam (`ProviderLoop+Testing`): overrides the environment, the
    /// container EOS snapshot, and the production CBv2 engine builder used
    /// by `makeEngineV2BundleForSlot`. nil in production.
    internal var engineV2SlotHooks: EngineV2SlotHooks?
    /// Stands in for `ClusterGPUHold.productionServesHere` in tests of the load's production guard. nil in production.
    internal var productionServesForTesting: (@Sendable () -> String?)?
    /// Stands in for the shipping profile this process applied at start (`SDKFeatureDefaults.appliedProfile`) in
    /// tests of the load and switch guards. nil in production.
    internal var appliedShippingProfileForTesting: SDKFeatureDefaults.AppliedShippingProfile?
    #if DEBUG
    /// Replaces the GLM publication verdict so its unwind is testable without
    /// an undersized real pool.
    internal var glm5NextPublicationRefusalForTesting: (@Sendable (EngineV2Bridge) async -> String?)?
    #endif

    /// Operator-configured hard cap on concurrent model slots
    /// (`backend.maxModelSlots`). This is the memory-safety ceiling: the
    /// effective cap never exceeds it. A provider configured with `1` has opted
    /// out of concurrency and stays single-slot regardless of how many builds
    /// it advertises.
    private let configuredMaxModelSlots: Int

    /// Number of de-duplicated models advertised at startup. The effective cap
    /// never drops below this, so a provider that booted advertising N models
    /// can always hold those N resident (subject to the configured hard cap).
    private let startupModelCount: Int

    /// Effective concurrent-slot cap. Tracks the LIVE advertised-model count
    /// rather than freezing it at startup, so a verified prefetch that adds a
    /// new build (via `applyVerifiedPrefetch`) lets the provider hold old+new
    /// resident concurrently during a zero-downtime migration. Always clamped
    /// to `[1, configuredMaxModelSlots]` and floored at `startupModelCount`.
    /// Read by the slot-cap guards as the current cap.
    internal var maxModelSlots: Int {
        let live = max(startupModelCount, advertisedModels.count)
        return max(1, min(configuredMaxModelSlots, live))
    }

    /// Counterfactual slot limit for planning; observing more cached models
    /// never changes the ordinary runtime's effective `maxModelSlots`.
    internal var autopilotPlanningMaxModelSlots: Int {
        min(configuredMaxModelSlots, max(maxModelSlots,
            Set(autopilotInventoryModels.keys).union(advertisedModels.keys).count))
    }

    /// Maps request IDs to the model they're running on, so the idle
    /// monitor knows which model has in-flight work.
    internal var requestToModel: [String: String] = [:]

    /// The latest unload decisions and their causes (`noteResidencyUnload`), oldest first, for the daemon state.
    internal var recentUnloads: [DaemonState.UnloadRecord] = []

    /// Per-model count of in-flight requests from the LOCAL HTTP endpoint
    /// (unified mode), used to keep eviction and the idle monitor from pulling a
    /// model out from under a local stream. See `LocalReservationCounter`.
    internal var localReservations = LocalReservationCounter()

    // Residency operations outlive WebSocket reconnects; never clear uncertain
    // ownership on a transport timeout. Fresh heartbeats reconcile completion.
    internal var autopilotTimingHistory = ModelAutopilotHistory()
    internal var autopilotTimingLoaded = false
    internal var autopilotLastElapsedMs: Int64 = 0
    internal var autopilotLastReleaseMs: Int64 = 0
    internal var autopilotLastLoadMs: Int64 = 0
    internal var autopilotSettingsOverride: ModelAutopilotSettings?
    internal var autopilotControl: ModelAutopilotControl?
    internal var autopilotCommand: ModelAutopilotCommand?
    internal var autopilotTask: Task<Void, Never>?
    internal var autopilotMutationStarted = false
    internal var autopilotGeneration: UInt64 = 0
    internal var autopilotHistory: [String: (command: ModelAutopilotCommand, status: ModelAutopilotStatus.State,
        error: String?, detail: String?)] = [:]
    internal var autopilotHistoryOrder: [String] = []
    internal var autopilotLastCommandId: String?
    internal var autopilotLastCommandStatus: ModelAutopilotStatus.State?
    internal var autopilotResidentSince: [String: ContinuousClock.Instant] = [:]
    internal var autopilotLeaseUntil: [String: ContinuousClock.Instant] = [:]
    internal var autopilotFreeNoEvictGb: Double?
    internal var autopilotDeferredDesiredModels: [CoordinatorMessage.DesiredModelEntry]?
    internal var autopilotDeferredDrops: Set<String> = []
    /// Explicit desired-build retirements, never inferred from missing catalog
    /// entries. Release cleanup is distinct from network placement authority.
    internal var autopilotSupersededModels: Set<String> = []
    /// Inventory targets of succeeded operations that keep serving after the
    /// lease (`ProviderLoop+AutopilotPlacement`). A restart restores them from
    /// `autopilotPlacementRecord` (`ProviderLoop+AutopilotRelaunch`).
    internal var autopilotAdoptedModelIDs: Set<String> = []
    /// Which resident models Autopilot placed, as last read or written.
    internal var autopilotPlacementRecord = AutopilotPlacementRecord()
    /// Per-loop location for the placement record (default:
    /// `AutopilotPlacementStore.path()`); tests set it.
    internal var autopilotPlacementsFileOverride: URL?
    /// The placements this start keeps, until the startup preload settles them.
    internal var autopilotRelaunchKept: [String] = []
    /// The models Autopilot owned on this Mac before this start, read once at
    /// the top of `run()` (`captureAutopilotPriorOwned`); nil when unknown.
    internal var autopilotPriorOwnedModels: Set<String>?
    /// Tests only: the files' current fingerprint (nil: read them).
    internal var autopilotRelaunchFingerprintOverride: (@Sendable (String) -> String?)?
    /// Placement holds by model. An expired hold stays as the idle anchor
    /// until the placement ends; only an unexpired hold protects a slot.
    internal var autopilotHolds: [String: AutopilotHold] = [:]
    /// Download settings read from the config file by the policy refresh;
    /// nil until they first differ from the start configuration.
    internal var autopilotDownloadSettingsOverride: AutopilotDownloadSettings?
    /// The last `download_storage` report and when it was measured.
    internal var autopilotDownloadStorage: ModelAutopilotDownloadStorage?
    internal var autopilotDownloadStorageAt: ContinuousClock.Instant?
    /// Downloads on the operator's behalf (`ProviderLoop+AutopilotDownload`):
    /// a prefetch coordinator whose verified builds join the Autopilot set
    /// rather than the advertised set. Created on the first request.
    internal var autopilotDownloadCoordinator: ModelPrefetchCoordinator?
    /// Builds added to the Autopilot inventory since the last registration;
    /// the coordinator learns inventory metadata only from `register`.
    internal var autopilotInventoryAwaitingRegistration: Set<String> = []
    /// When the current batch of `autopilotInventoryAwaitingRegistration`
    /// began to wait; nil while nothing waits.
    internal var autopilotInventoryAwaitingSince: ContinuousClock.Instant?
    /// Last check that cached Autopilot builds are still on disk.
    internal var autopilotCacheSweepAt: ContinuousClock.Instant?
    /// Background verification of the cached builds the start path left
    /// unhashed (`startAutopilotCandidateVerification`); cancelled at shutdown.
    internal var autopilotCandidateVerification: Task<Void, Never>?
    internal var autopilotCandidateVerificationDone = false
    /// Last look for builds the operator downloaded while the provider runs
    /// (`rescanAutopilotOperatorDownloads`).
    internal var autopilotOperatorRescanAt: ContinuousClock.Instant?
    /// The running look, if any; it stops between builds once shutdown starts.
    internal var autopilotOperatorRescan: Task<Void, Never>?
    /// The snapshot already tried for each such build, by model ID.
    internal var autopilotOperatorRescanTried: [String: String] = [:]
    /// Replaces the registered-connection check and the planned reconnect of
    /// `refreshAutopilotInventoryRegistration` in tests; nil in production.
    internal var autopilotRegistrationSeamForTesting:
        (registered: @Sendable () async -> Bool, reconnect: @Sendable () -> Bool)?
    /// Unix milliseconds at which each reported busy reason was first
    /// continuously observed.
    internal var autopilotBusyClock = ContinuityClock<ModelAutopilotBusyReason, Int64>()
    internal var transitionWatchdog = TransitionWatchdog()
    /// The operation the watchdog cancelled. It fails as `transition_stalled`
    /// even when an unload or load it was awaiting completes afterwards: it
    /// then records no lease or placement, and completed steps stay done.
    internal var autopilotStalledCommandId: String?
    /// The watchdog asked the startup preload to stop before its next model.
    internal var startupPreloadStopRequested = false
    /// The startup preload candidate in progress and when it began. The
    /// watchdog ages it from that instant even though supervision starts
    /// only after the registration gate.
    internal var startupPreloadCandidate: (model: String, startedAt: ContinuousClock.Instant)?
    /// Advances on every reslice-gate acquisition, so the transition watchdog
    /// ages each acquisition separately.
    internal var resliceGateGeneration: UInt64 = 0
    /// Stamped when a load, startup candidate, advertisement or model switch
    /// begins, so a retry within one capacity tick is a new occurrence.
    internal var transitionGenerations = TransitionGenerations()


    /// The running local OpenAI HTTP server task (unified mode), if any.
    internal var localServerTask: Task<Void, Never>?
    /// Why that server couldn't listen, for `status` and `local` (`DaemonState.localAPIFailure`); nil while it
    /// listens or there is none.
    internal var localEndpointFailure: DaemonState.LocalAPIFailure?
    /// A local API this start opens only once its models are checked.
    internal var awaitsLocalAPI = false
    /// What this service read for its registration itself (`RegistrationRead`);
    /// nil until then, and where the start command read it.
    public internal(set) var registrationNumbers: RegistrationRead.Numbers?
    internal var earlyKernelList = EarlyKernelList.shared
    /// Set while, and after, this start loads model by model.
    internal var startupModelReads: StartupModelReads?
    /// The local API's place in the start has passed while models were read.
    internal var opensLocalAPIOnceRead = false

    /// Guards against concurrent loads. `modelsLoading` tracks which models
    /// are mid-load; waiters suspend until the first loader finishes.
    /// `isLoadingAny` serializes loads so two large models don't interleave
    /// eviction decisions and overcommit memory.
    internal var loadingWaiters: [String: [CheckedContinuation<Void, any Error>]] = [:]
    internal var modelsLoading: Set<String> = []
    internal var pendingLoadLeases: [String: PendingModelLoadLease] = [:]
    /// Models being retired (failed self-test) — a tombstone held across the
    /// retirement's unload drain. Prefetch must not re-advertise a tombstoned
    /// id: with the slot still resident during the drain, `prefetchPreCheck`
    /// reports `.alreadyAvailable` and the verified-insert path would undo
    /// the fail-closed local un-advertisement.
    internal var retiringModels: Set<String> = []
    /// Weight hash that FAILED the load self-test, by model id — persistent
    /// (unlike the `retiringModels` tombstone, which only covers the
    /// retirement's own window): a prefetch verification whose scan/hash
    /// suspension spans an ENTIRE retirement would otherwise observe no
    /// tombstone and re-advertise the failed build, which could then reload
    /// and serve without re-passing the self-test (ABA). A verified build
    /// with a DIFFERENT hash is genuinely new bytes and clears the entry.
    internal var failedSelfTestHashes: [String: String] = [:]
    /// Monotonic sequence for activation-reserve pushes into `kvBudget`.
    /// Every push is stamped under THIS actor's isolation, so the epoch
    /// order equals the true serving-set mutation order — the budget actor
    /// discards a stale push that lands after a newer one (cross-actor
    /// jobs from different tasks are not FIFO, so pushed values alone are
    /// not linearizable).
    internal var activationReserveEpoch: UInt64 = 0

    /// The single pending post-retirement reconnect (see
    /// `scheduleRetirementReconnect`): a burst of failed-self-test
    /// retirements coalesces into one re-registration, fired once
    /// box-wide in-flight work has drained.
    internal var pendingRetirementReconnect: Task<Void, Never>?
    internal var plannedReconnectTaskGeneration: UInt64 = 0
    internal var plannedReconnectRevision: UInt64 = 0
    internal var issuedReconnectRevision: UInt64 = 0
    internal var connectionGeneration: UInt64 = 0
    internal var disconnectBarrierPending = false

    /// Admission barrier across the post-retirement reconnect: raised on
    /// the actor immediately before the socket is closed, cleared when the
    /// new session connects. Without it a routed request could be admitted
    /// in the hop between the drain's last observation and the close, only
    /// to be cancelled by the `.disconnected` handler.
    internal var isReconnectingAfterRetirement = false

    /// Builds a verified prefetch is about to advertise: pinned into the
    /// live reserve basis (`resolvedActivationReserveBytes`) from just
    /// before the reserve push until the id joins `advertisedModels`, so a
    /// load admitted during the push's suspension already resolves its gate
    /// and fleet budget against the raised floor.
    internal var pendingAdvertise: Set<String> = []

    /// Desired builds whose verified prefetch was deferred for a CAPACITY
    /// reason (the reserve raise would strand a resident slot, or a load
    /// was in flight). The bounded backoff retries them for ~18 minutes;
    /// the capacity change that actually frees the room (an idle unload at
    /// the 60-minute default, a load finishing) can come later, so those
    /// events re-offer every id here with a fresh budget
    /// (`retryReserveDeferredPrefetches`). Cleared when the build
    /// advertises or leaves the desired set.
    internal var reserveDeferredPrefetches: Set<String> = []

    /// One-shot wake-ups for deferrals kept because their prefetch attempt
    /// was still finishing when a capacity change fired: each waits for the
    /// coordinator's attempt to reach terminal cleanup, then re-offers.
    /// Without it an explicit `prefetch_model` (no desired backoff) would
    /// wait for an unrelated later capacity event that may never come.
    internal var deferredPrefetchWakeups: [String: Task<Void, Never>] = [:]
    internal var loadGateWaiters: [CheckedContinuation<Void, Never>] = []
    internal var isLoadingAny: Bool = false
    /// True while surviving slots' idle Metal residency heartbeats are paused
    /// for an active Autopilot command or model load transition.
    internal var idleResidencyHeartbeatsSuppressed: Bool = false
    internal var idleResidencyHeartbeatSuppressionGeneration: UInt64 = 0
    internal var isShuttingDown: Bool = false
    internal var servingDrain = ProviderDrain()
    /// Synchronized state for system sleep teardown: marks admission closed
    /// without an actor hop and retains the single background cleanup task
    /// even when the power callback's bounded wait expires.
    internal let sleepTeardownState = SleepTeardownState()
    /// Test seams, nil in production: substitute coordinator shutdown and MLX
    /// cache reclamation in sleep-teardown tests without opening the GPU.
    internal var sleepTeardownCoordinatorShutdownForTesting: (@Sendable () async -> Void)?
    internal var sleepTeardownClearCacheForTesting: (@Sendable () -> Void)?
    /// Add-on holds (`ProviderLoop+AddonHold`): active holds and recent
    /// outcomes, the drain-and-unload driver, the lease monitor and the local
    /// socket. `addonHoldPaths` stays nil when no add-on service runs.
    internal var addonHolds = AddonHoldBook()
    internal var addonHoldTask: Task<Void, Never>?
    internal var addonHoldGeneration: UInt64 = 0
    internal var addonHoldMonitorTask: Task<Void, Never>?
    internal var addonIPCServer: AddonIPCServer?
    internal var addonHoldPaths: AddonHoldPaths?
    /// Test seams: isolated paths, a peer check, a wall clock and the drain
    /// and settle bounds.
    internal var addonHoldPathsOverride: AddonHoldPaths?
    internal var addonPeerAuthenticatorOverride: AddonIPCServer.Authenticate?
    internal var addonHoldNowMs: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    internal var addonHoldDrainTimeout: Duration = ProviderLoop.addonHoldDrainTimeoutDefault
    internal var addonHoldSettleTimeout: Duration = ProviderLoop.addonHoldSettleTimeoutDefault
    /// Internal, nil in production: suspends the drain bound's cancellation
    /// pass where a release can interleave with it.
    internal var addonHoldBeforeCancellingStragglersForTesting: (@Sendable () async -> Void)?
    /// Me first (`ProviderLoop+MeFirst`): the owner pause's state machine,
    /// nil while me first is off; the one timer that ends the pause, armed
    /// when the owner's idle time starts counting and gone once the pause
    /// ends; and the wall clock (Unix milliseconds), a test seam.
    internal var meFirst: MeFirstPolicy?
    internal var meFirstResumeTimer: Task<Void, Never>?
    internal var meFirstTimerGeneration: UInt64 = 0
    internal var meFirstNowMs: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    var coalesceTerminalCapacity = ProcessInfo.processInfo.environment[ProviderLoop.coalesceTerminalCapacityKey] == "1"
    var coalesceAdmitCapacity = ProcessInfo.processInfo.environment[ProviderLoop.coalesceAdmitCapacityKey] == "1"
    /// Test seam, nil in production: replaces the capacity rebuild, which
    /// reads MLX's Metal allocator, so loop tests on a serving Mac never open
    /// the GPU.
    internal var capacityRebuildForTesting: (@Sendable () async -> Void)?
    /// Test seam, nil in production: replaces a coordinator request's
    /// terminal read of MLX's allocator (active and peak bytes), for the same
    /// reason.
    internal var terminalMemoryForTesting: (@Sendable () -> (active: Int64, peak: Int64))?
    #if DEBUG
    /// Test seam, false in production: every later coordinator request's usage
    /// seal fails, as a failed seal would.
    internal var usageSealFailsForTesting = false
    /// Test seam, false in production: every later blind request's usage
    /// signature fails, as a failed signer would.
    internal var blindUsageSigningFailsForTesting = false
    #endif
    /// Test seam, nil in production: awaited by a coordinator request's
    /// handler right after its cancellation token is registered, so a test
    /// can give way at that point and check the handler's exits.
    internal var afterTokenRegisteredForTesting: (@Sendable (String) async -> Void)?
    /// How long shutdown waits for each slot's unload (`unloadAllModelsForShutdown`).
    /// Production keeps `defaultShutdownUnloadWait`; only a test shortens it.
    internal var shutdownUnloadWait: Duration = ProviderLoop.defaultShutdownUnloadWait
    internal var lifecycleStatus = ProviderDrainStatus()
    internal var lastLifecycleTelemetry: ProviderDrainStatus?
    internal var lifecycleDrainTask: Task<ProviderDrainStatus, Never>?
    internal var lifecycleDrainRequestID: String?
    internal var lifecycleCommandReceived = false
    internal var lifecycleMonitorTask: Task<Void, Never>?
    internal var modelSwitchTask: Task<ProviderModelSwitchStatus, Never>?
    internal var modelSwitchStatus = ProviderModelSwitchStatus()
    /// IO-only seams keep validation on real scanner/hash paths in lifecycle tests.
    internal var modelSwitchSnapshotResolver: @Sendable (String) -> URL? = { ModelScanner.resolveLocalPath(modelID: $0) }
    internal var modelSwitchWeightHasher: @Sendable (URL, String) -> String? = { WeightHasher.computeHash(snapshotDir: $0, modelID: $1) }
    /// The full weight read of a serving load (`readVerifiedWeights`).
    internal var loadWeightReader: @Sendable (URL, String) -> VerifiedWeightFiles? = { directory, _ in
        VerifiedWeightFiles.read(snapshotDir: directory)
    }
    /// The verified weight files each loading or loaded model reads through,
    /// registered from its pre-load read until it unloads or its load fails.
    internal var verifiedWeightFiles: [String: VerifiedWeightRegistry.Registration] = [:]
    /// Invalidates prefetch work begun before an operator replaced the set.
    internal var modelSelectionRevision: UInt64 = 0
    internal var modelAdvertisementsInFlight = 0
    /// Distinguishes an explicit switch back to the already-saved IDs from
    /// unchanged TOML while a manual foreground override was serving.
    public internal(set) var hasPersistedModelSwitch = false
    internal var acceptedLifecycleRequests: Set<String> = []
    /// When the coordinator cancelled an accepted request that has not
    /// finished yet. Its client is gone; see `coordinatorRequestsInFlight`.
    internal var coordinatorCancelledAt: [String: ContinuousClock.Instant] = [:]
    /// How long a lifecycle drain still counts an accepted request after its
    /// coordinator cancelled it (`coordinatorRequestsInFlight`).
    internal var orphanedRequestGrace: Duration = .seconds(30)
    /// Requests that released the work FIFO at a model-load wait and have not
    /// returned yet (`ProviderLoop+WorkFIFO.swift`).
    internal var releasedAdmissions: [String: ReleasedAdmission] = [:]
    internal var coldLoadReleasesWorkFIFO = WorkFIFOPolicy.releasesColdLoadWaits()
    /// Coordinator requests read off the connection whose admission has not
    /// returned yet, and the coordinator cancels held for them
    /// (`ProviderLoop+WorkFIFO.swift`).
    internal var unreturnedCoordinatorAdmissions: [String: Int] = [:]
    internal var cancelsAwaitingAdmission: Set<String> = []
    /// The ciphertext bytes those requests hold, against
    /// `coordinatorQueueBudget` (`ProviderLoop+WorkFIFO.swift`).
    internal var queuedCoordinatorBytes = 0
    internal var coordinatorQueueBudget = CoordinatorQueueBudget.standard
    /// The reason of a coordinator cancel `handleCancellation` has not applied yet.
    internal var coordinatorCancelReasons: [String: CoordinatorCancelReason] = [:]
    internal let localResponseTracker = LocalResponseTracker()
    internal var mtpStagingReservations = MTPStagingReservations()
    internal var mtpAdmissionDrains = MTPAdmissionDrains()
    /// `[backend] regrow_idle_unload`: whether a regrow may unload an idle
    /// survivor when the durable budget can't keep every floor. Default off.
    internal var regrowIdleUnloadEnabled = false
    /// The last regrow's shortfall (`RegrowPlan.shortfallBytes`), for tests.
    internal var lastRegrowShortfallBytes: Int?
    /// Idle survivors a regrow chose to unload: ceiling 0, their unload queued
    /// outside the re-slice gate. Every admission path refuses them. Not
    /// survivors of any later regrow; their weights still count in the fleet
    /// budget until they leave `modelSlots`.
    internal var regrowPendingUnload: Set<String> = []
    #if DEBUG
    /// Test seam: awaited at each `RegrowHoldPoint` (`setRegrowHoldForTesting`).
    internal var regrowHoldForTesting: (@Sendable (RegrowHoldPoint) async -> Void)?
    #endif
    /// The queued regrow unloads; each one removes itself when it ends
    /// (`awaitRegrowUnloadsForTesting` waits for them).
    internal var regrowUnloadTasks: [UUID: Task<Void, Never>] = [:]
    #if DEBUG
    /// Test seam: while set, queued regrow unloads wait (`holdRegrowUnloadsForTesting`).
    internal var regrowUnloadHeld = false
    #endif
    internal var mtpUpgradeMonitorTask: Task<Void, Never>?
    internal var modelRevisionMonitorTask: Task<Void, Never>?
    internal var modelRevisionAttempt: (entry: CoordinatorMessage.DesiredModelEntry, task: Task<Void, Never>)?
    internal var desiredModelRevisions: [String: CoordinatorMessage.DesiredModelEntry] = [:]
    internal var modelRevisionDiskShortfalls: [String: ModelRevisionDiskShortfall] = [:]
    internal var revisionUpdatesInProgress = Set<String>()
    internal var modelRevisionActivationID: String?
    internal var failedModelRevisionRestores: [String: UUID] = [:]
    internal var prefetchPublicationCounts: [String: Int] = [:]
    internal var mtpUpgradeTransitions: Set<String> = []
    internal var mtpUpgradeWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]


    /// Phase of a graceful auto-update cycle. Drives admission: in `.draining`
    /// we refuse new requests (503 reroute) so in-flight work can finish before
    /// the hot-swap restart. See `AutoUpdateController`.
    ///   - `.idle`:       normal serving (no update in progress)
    ///   - `.installing`: a newer release is downloading/staging; STILL serving
    ///   - `.draining`:   bundle staged; refusing new requests while in-flight
    ///                    work finishes, then commit + restart
    internal enum UpdatePhase: Sendable, Equatable {
        case idle
        case installing
        case draining
    }
    internal var updatePhase: UpdatePhase = .idle

    /// Verified update bundle staged on disk during `.installing`, awaiting the
    /// post-drain commit. The live layout is untouched until the commit, so a
    /// request can never observe a half-replaced bundle. Consumed by
    /// `commitStagedUpdateBundle`; discarded by `resumeServingAfterUpdate`.
    internal var stagedUpdateBundle: SelfUpdater.StagedBundle?
    /// Kernel-owned cross-process lease held from update check through commit.
    /// It serializes this actor with watchdog, startup, and manual updater
    /// processes; released on every non-restart exit and immediately after a
    /// durable commit.
    internal var updateSession: SelfUpdater.UpdateSession?
    /// Cluster member only: the supervisor's drain for the pair's coordinated update that owns admission (its request
    /// id), and the task that waits for the accepted requests and then holds the drain (`ProviderLoop+ClusterUpdateDrain`).
    internal var clusterUpdateDrainID: String?
    internal var clusterUpdateDrainTask: Task<Void, Never>?

    /// Latest desired_models push received while admission is closed. A switch
    /// clears obsolete state before committing, then replays the fresh snapshot
    /// after reopening; an aborted update likewise replays its deferred state.
    /// Reconnecting providers receive a new snapshot during registration.
    internal var deferredDesiredModels: [CoordinatorMessage.DesiredModelEntry]?

    /// Models remain tracked while their scheduler is tearing down so
    /// reentrant loads cannot start against memory that has not been freed yet.
    internal var modelsUnloading: Set<String> = []
    /// A removed slot's survivors may still have their old, shared grants.
    internal var pendingSurvivorRegrowth: [UUID: String] = [:]
    internal var unloadingWaiters: [String: [CheckedContinuation<Void, any Error>]] = [:]
    /// Unloads that could not prove their engine stopped (`failUnload`). The
    /// model keeps its slot and stays in `modelsUnloading`, still charged,
    /// until the process restarts; every wait for its unload ends with this.
    internal var failedUnloads: [String: any Error] = [:]
    internal var qwen4MemoryRetirement: NativeMemoryRetirementWindow?
    /// Set when a Nemotron Super slot retires: macOS returns its ~80 GB of
    /// physical pages up to about a second after Metal drops them, so any
    /// load inside the window re-samples instead of refusing.
    internal var nemotronSuperMemoryRetirement: NativeMemoryRetirementWindow?
    /// Set when this process gave memory back that a load can take: a model it
    /// unloaded, checkpoints that waited in memory. macOS shows it up to a
    /// second late (`host_statistics64` repeats its last answer to a program
    /// that asks often), so a load samples again before it unloads another
    /// model or refuses, and checks each new figure against macOS's current one.
    internal var loadMemoryRetirement: NativeMemoryRetirementWindow?

    /// Serializes KV-GRANT mutations: the load-side re-slice
    /// (`resliceAndBuildEngineV2Slot` — snapshot grants → shrink → build →
    /// grow/restore) and the unload-side regrow (`resliceGrowSurvivors`).
    /// Loads are already serialized by `isLoadingAny`, but unloads are NOT
    /// (the idle monitor calls `unloadModel` from its own task) — without
    /// this gate an idle-timeout regrow could interleave between a load's
    /// shrink and its newcomer construction, transiently pushing
    /// Σ(grants) past the fleet budget or overwriting a restore-on-throw.
    /// Same waiter idiom as `loadGateWaiters`. Deadlock-free: neither
    /// gated section calls the other (the eviction-path `unloadModel`
    /// inside `ensureModelLoaded` runs BEFORE the load's re-slice section).
    internal var isReslicing: Bool = false
    internal var resliceGateWaiters: [CheckedContinuation<Void, Never>] = []

    /// Wedge self-recovery bookkeeping (`ProviderLoop+EngineV2Liveness`):
    /// per-model timestamp of the last recovery ATTEMPT (the legacy
    /// `lastSelfRestartAt` cooldown anchor — a second confirmed wedge
    /// inside `engineV2RecoveryCooldown` unloads the slot instead of
    /// thrashing rebuilds).
    internal var engineV2LastRecoveryAt: [String: ContinuousClock.Instant] = [:]
    /// Unlike network request pins, maintenance ownership survives disconnect.
    internal var engineV2RecoveryInProgress: Set<String> = []

    /// Tracks in-flight inference tasks by request ID so they can be cancelled.
    internal var inflightTasks: [String: Task<Void, Never>] = [:]

    /// Request resume v1 (`ProviderLoop+RequestResume.swift`): each resumable
    /// request by its generation's own request id, that request id by resume
    /// id, and the generation an attached dispatch's request id names.
    internal var resumableRequests: [String: ResumableRequestEntry] = [:]
    internal var resumableRequestByResumeID: [String: String] = [:]
    internal var attachedResumeRequests: [String: String] = [:]
    internal var resumableRequestSequence: UInt64 = 0
    internal var heldRequestExpiryTask: Task<Void, Never>?
    /// `RequestResume.window`; tests set it.
    internal var requestResumeWindow: Duration = RequestResume.window
    /// `RequestResume.maxBufferedOutputBytes`; tests set it.
    internal var requestResumeMaxBufferedBytes = RequestResume.maxBufferedOutputBytes
    /// When the connection-control reader saw each connection end, oldest
    /// first, one per `.disconnected` the work loop has not handled yet
    /// (`noteCoordinatorDisconnect`): the resume window counts from the
    /// disconnect, not from when work ahead of it let the handler run.
    internal var coordinatorDisconnectStamps: [ContinuousClock.Instant] = []

    /// A detached task can finish before the actor stores it in `inflightTasks`.
    /// Track that edge so the post-spawn registration does not leave a stale task.
    internal var completedBeforeTaskRegistration = Set<String>()

    /// Profiler accumulators for requests between `handleInferenceRequest`
    /// entry and their terminal, keyed by coordinator request id so
    /// `handleCancellation` can stamp cancel receipt / derive the cancel
    /// stage. Removed on every exit path (early reject, finish, cancel-all).
    internal var inflightProfiles: [String: RequestProfileBuilder] = [:]

    /// The answers the engines are writing, for `darkbloom status`; sampled
    /// each capacity tick (`refreshRunningRequests`).
    internal var runningRequestTracker = RunningRequestProgressTracker()
    internal var runningRequests: [DaemonState.RunningRequest] = []

    /// Last kernel memory-pressure level reported by `MemoryPressureMonitor`
    /// (heartbeat `backend_capacity.telemetry.memory_pressure_level`).
    /// Written from the monitor's dispatch queue, read on the actor — hence
    /// the lock. The DispatchSource never fires `.normal`, so each capacity
    /// refresh probes `kern.memorystatus_vm_pressure_level` to clear a
    /// recovered warning/critical level.
    internal nonisolated let lastMemoryPressureLevel = MemoryPressureLevelBox()

    /// Mutable advertised-model set, seeded from `loopConfig.models`. Background
    /// prefetch appends newly-verified builds at runtime so they become
    /// loadable/servable and appear in the local `/v1/models` catalog without a
    /// restart. Keyed by model id; never drops the currently-served model. The
    /// `CoordinatorClient` keeps its own mirror (`AdvertisedModelStore`) for the
    /// registration wire path; these are kept in sync via `advertiseModel`.
    internal var advertisedModels: [String: ModelInfo]

    /// Mutable model weight-hash map, seeded from `loopConfig.modelHashes`.
    /// Background prefetch records the verified build's weight hash here so the
    /// attestation challenge response (`active_model_hash` / `model_hashes`) and
    /// `syncWarmModelState` cover hotswapped models — otherwise the coordinator's
    /// per-model hash verification would be silently bypassed for them. Keyed by
    /// model id; weight hashes are immutable per build (a model id maps to one
    /// verified snapshot).
    internal var modelHashes: [String: String]

    /// Pending hard swaps: desired build id → the previous build to retire locally
    /// once the desired one verifies. Populated by the declarative `desired_models`
    /// reconcile, consumed (once) in `applyVerifiedPrefetch`.
    internal var desiredSwapDrop: [String: String] = [:]

    /// Desired builds from the latest declarative reconcile. If a build was once
    /// desired but disappears from a later desired set while its prefetch is still
    /// in flight, a late verified callback for that old build is ignored.
    internal var desiredPrefetchTargets = Set<String>()
    internal var staleDesiredPrefetches = Set<String>()

    /// Priority used for desired-build convergence prefetches (reconcile +
    /// retry), between an explicit coordinator `prefetch_model` default and
    /// urgent operator pushes.
    static let desiredModelsPrefetchPriority = 5

    /// Bounded-backoff retry state for failed DESIRED-build prefetches. One
    /// transient download failure must not strand the provider on the old build
    /// until an operator re-POSTs the alias: each failure of a still-desired
    /// build schedules one retry per delay below, then gives up until the next
    /// desired_models push (which resets the budget). Delays are injectable for
    /// tests via `setDesiredPrefetchRetryDelaysForTesting`.
    internal var desiredPrefetchRetryDelays: [Duration] = [
        .seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600),
    ]
    internal var desiredPrefetchRetryAttempts: [String: Int] = [:]
    internal var desiredPrefetchRetryTasks: [String: Task<Void, Never>] = [:]

    /// Background model-build prefetcher. Owns coalescing, throttled progress,
    /// cancellation, and the verified→advertise hook (which also performs the
    /// hard-swap drop of the superseded build). Built lazily in `run()` so it can
    /// capture `self` and the live coordinator client.
    internal var prefetchCoordinator: ModelPrefetchCoordinator?

    /// The live coordinator client, retained so the verified-prefetch hook can
    /// re-register the updated advertised set, and so weight-hash refreshes can be
    /// pushed into reconnect registrations (models[].weight_hash drives the
    /// coordinator's per-model catalog routing filter). Set in `run()`.
    internal var coordinatorClient: CoordinatorClient?

    // MARK: - Native pair member (private cluster staging, fail-closed)

    /// Set when the serving configuration closes; member installation is only
    /// valid before serving starts.
    internal var nativePairConfigurationClosed = false
    /// The staged member control owner; installed only in member mode.
    /// `nativePairMemberStatus` stays nil in ordinary solo serving.
    internal var nativePairMemberControl: NativePairMemberControl?
    /// How long a stopping member waits for its pair session's release
    /// receipt (`releaseClusterMemberSessionBeforeClose`); checks shorten it.
    internal var memberSessionReleaseTimeout: TimeInterval = ProviderLoop.memberSessionReleaseTimeoutSeconds

    // MARK: - Cluster member connection state

    /// Identity of the current accepted member control connection; nil while
    /// unacknowledged or after a boundary. Never a grant by itself.
    internal var memberConnectionID: UUID?
    /// Whether any connection on this loop completed member acceptance; used by
    /// `clusterMemberStopsOnDisconnect` to end the loop after a later drop.
    internal var memberHadAcceptedConnection = false
    /// Set when the member's accepted connection ended or trust was lost; the
    /// event dispatcher consumes and stops instead of serving.
    internal var memberControlRequiresStop = false
    /// Why the member stopped (the first latched reason); nil while serving.
    public internal(set) var memberStopReason: String?
    /// Startup member-registration wait state (single waiter).
    internal var memberRegistrationWaiter: CheckedContinuation<Void, Error>?
    internal var memberRegistrationTimer: Task<Void, Never>?
    internal var memberRegistrationWaitID: UUID?
    /// The current wait's deadline, handed to the coordinator client so its
    /// reconnects stay inside it.
    internal var memberRegistrationWaitDeadline: ContinuousClock.Instant?
    /// Each member connection's negotiation window; nil keeps
    /// `ClusterMemberNegotiation.window`. Tests set it per loop.
    internal var clusterMemberNegotiationWindow: Duration?
    /// The pair slot this leader member serves (S09), at most one; nil on a
    /// follower and whenever the pair is not ready.
    internal var clusterPairSlot: ClusterPairSlotHandle?
    // Pair-only models require a coordinator that validates the pair inventory.
    var publishPairCache = ProcessInfo.processInfo.environment["DARKBLOOM_PAIR_CACHE_ADVERTISEMENT"] == "1"
    /// Keeps the member's published capacity current while a pair slot exists.
    internal var clusterPairCapacityTask: Task<Void, Never>?
    /// The last pair formation's warmup canary (S18), for the member heartbeat.
    internal var clusterPairWarmup: ClusterPairWarmupResult?
    /// The warmup canary's deadline; nil when the canary is off
    /// (`DARKBLOOM_CLUSTER_WARMUP=0`). Tests set it per loop.
    internal var clusterPairWarmupTimeoutSeconds: Double? =
        ProviderLoop.clusterWarmupEnabled() ? ProviderLoop.clusterWarmupTimeoutSeconds : nil
    /// When the pair slot's engine was first seen wedged ("crashed"), for the
    /// supervisor's liveness guard (S18).
    internal var clusterPairWedgedSince: ContinuousClock.Instant?
    /// The leader's serving context for committed starts (S10), the one
    /// start it serves (held from its serve until its session's stop), and
    /// the last start whose session stopped, which is never served after,
    /// with how that session ended.
    internal var clusterPairServing: ClusterPairServingContext?
    internal var clusterPairServingEpoch: UUID?
    internal var clusterPairServingEnded: (epoch: UUID, end: ClusterPairStopCause.SessionEnd)?
    /// The follower member's link serving of its committed starts; retained
    /// here because the session control holds its serving host weakly.
    internal var clusterPairFollower: DistributedMemberLinkFollower?
    /// The pair slot whose admission opened, once its warmup canary passed:
    /// the leader's local requests wait for it (`ProviderLoop+ClusterPairLocal`),
    /// and its API's gate opens and closes with it (`LocalPairGateResponder`).
    internal var clusterPairAdmissionOpenSlotID: UUID? {
        didSet { syncClusterPairGate() }
    }
    /// The leader's local requests on its pair's lanes: waiting, or holding one.
    internal var clusterPairLocalLanes = ClusterPairLocalLanes(limits: .fromEnvironment())

    /// Rate cap + trailing-edge coalescing for event-triggered heartbeats
    /// (routing v2, Phase 1). Driven from `updateAggregateCapacity()` — the
    /// choke point every material slot-state change already flows through.
    /// Loop-actor state; the pure policy lives in `CapacityEventHeartbeats`.
    internal var capacityHeartbeatThrottle = CapacityHeartbeatThrottle()
    /// Default-on `DARKBLOOM_PROVIDER_TELEMETRY_BATCH` gate (`=0` disables) for daemon-state
    /// snapshot writes (`ProviderLoop+Trust.writeDaemonState`).
    internal var providerTelemetryDaemonStateGate = ProviderTelemetryDaemonStateGate()
    internal var desktopActivityObservedAt: Double?

    /// The one in-flight trailing-edge timer servicing a
    /// `CapacityHeartbeatThrottle.Verdict.scheduled` verdict. Cancelled on
    /// shutdown; at most one exists because further changes inside the cap
    /// window coalesce.
    internal var trailingHeartbeatTask: Task<Void, Never>?

    /// The live outbound send handle (same one prefetch status flows through).
    /// Retained so `applyVerifiedPrefetch` can push an out-of-band
    /// `models_update` carrying the verified build's authoritative `ModelInfo`
    /// (including its computed weight hash) for the coordinator to cross-check
    /// before routing. Set in `run()`; injectable in tests via
    /// `installPrefetchCoordinatorForTesting`.
    internal var outboundSend: SendHandle?

    /// Tracks coordinator-driven preload tasks so they can be cancelled on shutdown.
    internal var preloadTasks: [String: Task<Void, Never>] = [:]

    /// Startup preload driver (`ProviderLoop+StartupPreload`). Non-nil while
    /// the boot-time preload of the selected model set is
    /// still running — it may outlive the registration gate when the
    /// `startup_preload_timeout_secs` deadline passes (loads continue in the
    /// background). Cancelled and awaited on shutdown alongside the
    /// coordinator-driven preloads.
    internal var startupPreloadTask: Task<Void, Never>?
    /// Wakes the registration gate when lifecycle draining starts, even if
    /// the preload driver is inside a slow model load.
    internal var startupPreloadGateWaiter: OneShotBoolContinuation?
    internal var startupReading = StartupWeightReading()
    /// Full reads made for the registration that loads of this start take.
    internal var startupReadOnce: StartupReadOnce?
    /// Those a load took, until its files were compared once more.
    internal var startupReadsInUse: [String: StartupReadOnce.KeptRead] = [:]
    /// Coalesces pre-registration teardown requested by the serve task and a
    /// concurrent signal handler. Detached from a cancelled schedule task.
    internal var preRegistrationCleanupTask: Task<Bool, Never>?
    /// Set once the coordinator event reader owns the normal shutdown path.
    internal var coordinatorEventLoopStarted = false
    /// Suffix of the startup plan not yet completed by the driver. Exposed in
    /// the daemon state so status can distinguish warmup from request loading.
    internal var startupPreloadPendingModels: [String] = []
    /// Selected models waiting to become resident again
    /// (`ProviderLoop+SelectedModelRecovery`).
    internal var selectedModelRecovery = SelectedModelRecovery()
    /// Replaces the recovery's no-eviction load in tests; nil in production.
    internal var selectedModelRecoveryLoadOverride: (@Sendable (String) async throws -> Void)?
    /// The config file's `enabled_models` as last read by the policy refresh;
    /// the running selection changes only at a start or a committed switch.
    internal var savedEnabledModels: [String]
    /// The `enabled_models` the last committed `darkbloom switch` saved and
    /// applied; nil until one does. `status` compares the saved filter with
    /// it, else with the start configuration's.
    internal var enabledModelsAtLastSwitch: [String]?

    /// Per-loop persistence location for embedded/qualification hosts and tests
    /// (default: `LoadedModelsStore.path()`).
    internal var loadedModelsFileOverride: URL?

    /// Autopilot's expiring exclusions (`ProviderLoop+AutopilotExclusions`),
    /// as last read from or written to their store.
    internal var autopilotExclusions = AutopilotExclusions()
    /// Per-loop location for the exclusion store (default:
    /// `AutopilotExclusionStore.path()`); tests set it.
    internal var autopilotExclusionsFileOverride: URL?
    /// The excluded models that are not resident, which every model list leaves out.
    internal var autopilotHiddenModels: Set<String> = []
    /// Set by `run()`: this loop publishes `autopilotHiddenModels` to the
    /// process-wide `AutopilotExclusionFilter`. Tests never do.
    internal var publishesAutopilotExclusionFilter = false

    /// Per-loop location for the daemon-state file `writeDaemonState()`
    /// persists to (default: `DaemonStateFile.path()`). Per-loop, unlike the
    /// process-global `DARKBLOOM_STATE_FILE` env var — two suites mutating
    /// that env concurrently can route one another's writes into each
    /// other's temp files (swift-testing runs suites in parallel;
    /// `.serialized` only orders tests WITHIN a suite).
    internal var daemonStateFileOverride: URL?

    /// Embedded qualification hosts and tests keep `run()` away from state shared with a
    /// real provider: the OOM marker and scan watermark in `~/.darkbloom`,
    /// the whole SSD prefix-cache root, and the process-wide APNs bridge.
    /// Normal serving enables these services.
    internal var serveUsesHostServices = true

    /// Whether this serving process has an APNs producer
    /// (`ProviderLoopConfig.apnsRelayAvailable`): the AppKit host's own
    /// registration, or the optional relay. Tracked separately from
    /// `serveUsesHostServices` so a process without one still runs host
    /// services without waiting on APNs token delivery.
    internal var serveHasAPNsRelay: Bool

    /// Bridge between the APNs producer and the serving loop (injectable in tests).
    internal var apnsBridge: APNsBridge = .shared

    /// Background watcher waiting for a late APNs device token after
    /// registration when an APNs producer runs. Cancelled on shutdown.
    internal var apnsLateTokenTask: Task<Void, Never>?

    /// APNs code-identity push receipt/reply history beside the state file.
    internal var apnsPushHistory: APNsPushHistoryStore {
        APNsPushHistoryStore(directory: (daemonStateFileOverride ?? DaemonStateFile.path()).deletingLastPathComponent())
    }

    /// Gate on the loaded-models persistence writes. `run()` flips it on at
    /// startup; it stays FALSE for `ProviderLoop` instances that never serve
    /// (unit tests exercising load/unload paths), so an unrelated test can
    /// never clobber the operator's real `~/.darkbloom/loaded-models.json`
    /// — that file is the next boot's preload plan. The test seam
    /// `setLoadedModelsFileForTesting` enables it together with a temp path.
    internal var loadedModelsPersistenceEnabled = false

    /// Where a verified managed-load hash is recorded for the next start's
    /// registration (`VerifiedWeightHashStore`). nil — no writes — until
    /// `run()` serves with host services, so tests never touch the real file.
    internal var verifiedWeightHashesFile: URL?

    /// Test seams for the startup preload driver: replace the real
    /// `ensureModelLoaded` / self-test decode / free-memory probe with
    /// scripted stubs so the plan, gate timing, admission, and
    /// fail-open/closed paths run without model weights or a live memory
    /// reading. nil in production.
    internal var startupPreloadLoadOverride: (@Sendable (String) async throws -> Void)?
    internal var startupSelfTestOverride: (@Sendable (String) async throws -> Duration)?
    internal var startupPreloadFreeMemoryOverride: (@Sendable () async -> Double)?

    /// Senders waiting for the terminal status of an in-flight preload.
    internal var preloadStatusSubscribers: [String: [SendHandle]] = [:]

    /// Ownership tokens for preload tasks — ensures deferred cleanup only
    /// removes an entry if it still belongs to the completing task.
    internal var preloadTaskIds: [String: UUID] = [:]

    /// Cached security posture from startup verification.
    internal var securityPosture: SecurityPosture?

    /// The coordinator request-signing keys blind requests are verified
    /// against (`BlindRequestRegistration.pinnedKeys`).
    internal var blindRequestPins = BlindRequestRegistration.pinnedKeys(for: .current)
    /// Client nonces of blind requests already served (`checkBlindBody`).
    internal var servedBlindClientNonces = CoordinatorServedRequests()

    #if DEBUG
    /// Stand-ins for the boot-settings reading (its command results and the kernel
    /// SIP value), set only by `setBootSettingsReadingForTesting`: startup then
    /// runs the real collector on them (`applySecurityHardening`). Debug builds only.
    internal var bootSettingsReadingOverride: (commands: SecurityCommandRunner, kernelSIP: SIPConfiguration?)?
    #endif

    /// When startup reads Secure Boot again after a failed read; tests shorten it.
    internal var secureBootReadRetry = SecureBootReadRetry.service
    /// The boot-settings refusals found before a connection, after startup:
    /// they ended the coordinator client, serving ends as at a stop, and the
    /// service then holds (`holdWithoutDarkbloomServing(_:afterServing:)`).
    internal var refusalsBeforeConnecting: [BootSecurityIssue]?
    /// No planned reconnect starts after such a refusal, including those an
    /// update's or add-on's resume would request.
    internal var registrationRefused: Bool { refusalsBeforeConnecting != nil }
    /// Keeps the daemon-state stamp fresh from such a refusal until the hold
    /// keeps it (`ProviderLoop+BootSecurityHold.swift`).
    internal var refusalLiveness: Task<Void, Never>?
    #if DEBUG
    /// A test's stand-in for whether native owners are retired (`nativeOwnersRetired`).
    internal var nativeOwnersRetiredForTesting: (@Sendable () async -> Bool)?
    #endif

    /// True while `holdWithoutDarkbloomServing` keeps serving off.
    internal var bootSecurityHoldActive = false
    /// The refusals it holds for, published in the daemon state meanwhile.
    internal var bootSecurityHoldKinds: [String]?

    /// Cached binary hash for attestation responses.
    internal var binaryHash: String?

    /// Per-model registration weight hashes (models[].weight_hash, which the
    /// coordinator's catalog routing filter reads). Seeded from the startup
    /// scan and refreshed by each verified load, so a reconnect registers the
    /// bytes this process last verified; unload keeps them for cold routing.
    /// Challenges never read this map: they report installed slots' digests
    /// (`ModelSlot.modelArtifactSHA256`).
    internal var liveModelHashes: [String: String]

    internal var modelHashFingerprints: [String: String]
    /// Diagnostics: the most recent trust_status from the coordinator and the
    /// most recent model-load failure, plus the daemon start time. Persisted to
    /// the daemon state file so `darkbloom status`/`doctor` can show the
    /// operator WHY they are / aren't earning. Start time uses wall-clock epoch
    /// (not ContinuousClock) so it survives across the CLI process boundary.
    internal var lastTrustStatus: DaemonState.Trust?
    /// The live coordinator connection as reported to `status`/`doctor`;
    /// nil until the coordinator client starts.
    internal var coordinatorConnection: DaemonState.CoordinatorConnection?
    /// When the coordinator's verdict for this connection last became "not
    /// routable" (`ProviderLoop+ServingAuthorizationRecovery`).
    internal var unauthorizedSince: Double?
    internal var lastUnauthorizedReconnectAt: Double?
    internal var unauthorizedReconnectAttempts = 0
    internal var unauthorizedReconnectJitter = Double.random(
        in: 0..<UnauthorizedConnectionRecovery.thresholdJitter)
    /// Most recent `runtime_status{verified:false}` from the coordinator.
    /// Cleared by `clearConnectionAuthorization()`; a stale record ages out
    /// separately in `StatusCommand.runtimeIntegrityStatusLine`. See
    /// `recordRuntimeOutdated` in `ProviderLoop+Trust.swift`.
    internal var lastRuntimeIntegrity: DaemonState.RuntimeIntegrity?
    /// When the last coordinator-triggered update check (from
    /// `runtime_status{verified:false}`) started, for
    /// `RuntimeOutdatedUpdateTrigger`'s 10-minute spacing. nil before the
    /// first trigger.
    internal var lastRuntimeUpdateCheckAt: Double?
    internal var lastModelLoadError: DaemonState.ModelLoadError?
    /// Live per-slot KV-backend + MTP posture, resampled once per capacity
    /// refresh (`updateAggregateCapacity`) because `mtpStatusSnapshot()` is
    /// an actor hop and `writeDaemonState()` is synchronous. Joined with
    /// `lastModelLoadError` at write time so a failure recorded BETWEEN
    /// refreshes still reaches the state file immediately.
    internal var lastLiveSlotPostures: [DaemonSlotPostureBuilder.LiveSlot] = []
    internal let startedAtEpoch: Double = Date().timeIntervalSince1970

    /// Keeps the network stack alive during sleep for the coordinator socket
    /// and APN push notifications. Held for the entire provider session.
    internal let networkAssertion = NetworkPowerAssertion()

    /// Background task that periodically checks idle state and unloads
    /// the model when the timeout has elapsed. nil when disabled
    /// (`idleTimeoutMins == 0` or model autopilot) or before `run()` starts it.
    internal var idleMonitorTask: Task<Void, Never>?

    /// Periodically refreshes provider-reported backend capacity so heartbeats
    /// reflect active/queued requests and adaptive batch-cap changes while
    /// long-running generations are still in flight.
    internal var capacityRefreshTask: Task<Void, Never>?
    /// Single in-flight coalesced background capacity refresh triggered by
    /// hot inference transitions (`scheduleAggregateCapacityUpdate`), plus a
    /// dirty flag and generation token so shutdown/restart races cannot spawn
    /// or clobber a task handle.
    internal var coalescedCapacityUpdateTask: Task<Void, Never>?
    internal var coalescedCapacityUpdatePending = false
    internal var coalescedCapacityUpdateGeneration: UInt64 = 0
    // All refreshes, including cleanup, tick and member snapshots, share this clock.
    var capacitySnapshotTicket: UInt64 = 0
    var capacityPublishedTicketForTesting: UInt64?
    /// Rebuild capacity on shared service acquisition/retirement, independently
    /// of slot counters and the periodic capacity monitor.
    internal var serviceAllowanceRefreshTask: Task<Void, Never>?
    /// Rebuild after once-only prompt/terminal measurements, independent of
    /// output tokens and the periodic monitor. The heartbeat throttle bounds sends.
    internal var performanceRefreshTask: Task<Void, Never>?
    /// Fires an event heartbeat as soon as an attention-only `SSDPrefixCache`
    /// completes its async startup disk scan (`scanReady: false -> true`).
    internal var prefixCacheReadyTask: Task<Void, Never>?

    /// Background task that periodically checks for provider updates and
    /// applies them automatically. nil when auto-update is disabled or
    /// before `run()` starts it.
    internal var autoUpdateTask: Task<Void, Never>?

    /// Tracked handle for the immediate update check `handleRuntimeOutdatedEvent`
    /// starts on `runtime_status{verified:false}`. Cancelled alongside
    /// `autoUpdateTask` at every stop/shutdown site so a coordinator-triggered
    /// check cannot outlive the loop. A trigger while this is still non-nil
    /// does not replace it (`triggerRuntimeOutdatedUpdateCheckIfDue`).
    internal var runtimeOutdatedUpdateTask: Task<Void, Never>?
    /// Identity token for `runtimeOutdatedUpdateTask`: the task clears its own
    /// tracked handle on exit only when this still matches, so a handle a
    /// teardown site already cleared is never clobbered.
    internal var runtimeOutdatedUpdateTaskID: UUID?

    /// Reacts to kernel memory pressure (reclaim MLX cache, mark an imminent
    /// OOM). Held for the loop's lifetime so the DispatchSource isn't
    /// deallocated. See `MemoryPressureMonitor` / `OOMDetector`.
    internal var memoryPressureMonitor: MemoryPressureMonitor?
    /// Provider pressure/drain signalling state (`pressure_signals` feature,
    /// default off). Written only by `ProviderLoop+PressureSignals.swift`.
    internal var pressureSignalSeq: UInt64 = 0
    internal var lastPublishedPressure: ProviderPressureSignal?
    internal var pressureShedRefusals: UInt64 = 0
    internal var pressureDrainDeadlineMs: Int64?
    /// What the last memory-protection event heartbeat said (`announceMemoryRefusalChange`).
    internal var memoryRefusalAnnounced = false
    internal var pressureInputsForTesting: (() -> ProviderPressurePolicy.Inputs)?
    internal var kernelMemoryPressureProbeForTesting: (() -> MemoryPressureLevel?)?

    /// Provider admission/backpressure/cancellation control
    /// (`ProviderLoop+AdmissionControl.swift`). Its gate holds no controller
    /// with the switch off, so none of the new arrival, cancel or metrics code
    /// runs and the serve-loop hot path takes no actor hop for it.
    internal nonisolated let admissionControlGate = ProviderAdmissionControlGate()

    internal let logger: ProviderLogger

    internal static let shutdownDrainTimeout: Duration = .seconds(600)
    internal static let preloadShutdownTimeout: Duration = .seconds(10)
    private static let bytesPerGiB: UInt64 = 1024 * 1024 * 1024

    // MARK: - Initialization

    public init(config: ProviderLoopConfig) throws {
        try self.init(
            config: config,
            attestationSigner: Self.createAttestationSigner()
        )
    }

    init(
        config: ProviderLoopConfig,
        attestationSigner: (any AttestationSigner)?,
        preloadTaskStarted: (@Sendable (String) -> Void)? = nil,
        beforeModelLoad: (@Sendable (String) async -> Void)? = nil,
        // Scripted slot fixtures must not inherit the test host's RAM.
        kvBudgetForTesting: GlobalKVCacheBudget? = nil,
        nativeMiMoRegistryForTesting: MiMoV26NativeLoadRegistry? = nil,
        logSinkForTesting: ProviderLogger.Sink? = nil,
        sepKeyManagerForTesting: SEPEphemeralKeyManager? = nil
    ) throws {
        self.logger = ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "loop",
            sink: logSinkForTesting)
        self.loopConfig = config
        self.serveHasAPNsRelay = config.apnsRelayAvailable
        self.regrowIdleUnloadEnabled = config.config.backend.regrowIdleUnload
        self.ordinaryServingModelIDs = Set(config.models.map(\.id))
        let enabledModels = config.config.backend.enabledModels
        self.operatorModelFilter = enabledModels.isEmpty
            ? nil : Set(enabledModels).union(config.models.map(\.id))
        self.savedEnabledModels = enabledModels
        self.autopilotInventoryModels = Dictionary(config.autopilotInventory.filter {
            !FlashNextLoadRefusal.blocks($0) && $0.weightHash?.isEmpty == false && EngineV2SupportedModels.isSupported(model: $0)
                && ModelRuntimeRequirements.isNetworkEligible(
                    modelID: $0.id, modelType: $0.modelType,
                    localOnlyModelIDs: config.localOnlyModelIDs, available: config.runtimeCapabilities)
        }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.nativeMiMoRegistry = nativeMiMoRegistryForTesting ?? .shared
        self.specDecFunnel = SpecDecArtifactFunnel(
            resolver: SpecDecResolver(),
            catalog: SpecDecCatalogLookup(coordinatorURL: config.coordinatorURL))
        // Architecture-derived supported set (v0.7.5 fail-loud): the v2
        // engine is the ONLY engine, so a model whose family has no CBv2
        // adapter can never serve — advertising it would invite requests
        // that always 5xx. Drop unsupported families here (the single
        // chokepoint: registration filters through this set, and the local
        // /v1/models reads it), and WARN so the operator sees why a model
        // on disk isn't advertised. A stale-catalog load request for a
        // dropped id then 404s at the advertised-set guard in
        // `ensureModelLoaded` — never a silent degrade.
        var advertised: [String: ModelInfo] = [:]
        var unsupportedModelIds: [String] = []
        var ineligibleModelIds: [String] = []
        for model in config.models where advertised[model.id] == nil {
            guard !FlashNextLoadRefusal.blocks(model), config.admitsModel(model.id, modelType: model.modelType)
            else {
                ineligibleModelIds.append(model.id)
                continue
            }
            // GLM serves only with its embedded MTP; never advertise a build
            // whose every load would refuse under this MTP configuration.
            if EngineV2SupportedModels.isSupported(model: model),
                GLM5NextLocalServing.isLoadable(model, mode: config.config.backend.mtpMode)
            {
                advertised[model.id] = model
            } else {
                unsupportedModelIds.append(model.id)
            }
        }
        self.advertisedModels = advertised
        self.modelHashes = config.modelHashes
        let generatedKeyPair = NodeKeyPair.generate()
        self.keyPair = generatedKeyPair
        self.signer = attestationSigner
        self.sepKeyManager = config.executionRole == .solo
            ? (sepKeyManagerForTesting ?? SEPEphemeralKeyManager.live(
                x25519PublicKey: generatedKeyPair.publicKeyBytes, signer: attestationSigner))
            : nil
        self.attestationBuilder = signer.map { AttestationBuilder(identity: $0) }
        self.stats = AtomicProviderStats()
        self.state = ProviderState()
        self.cancellationRegistry = InferenceCancellationRegistry()
        // The effective cap (`maxModelSlots`) is computed from the live
        // advertised set; here we capture the operator hard cap and the
        // de-duplicated startup count it is clamped against. Using the deduped
        // `advertised.count` (not raw `config.models.count`) keeps the startup
        // floor consistent with what is actually advertised.
        self.configuredMaxModelSlots = max(1, Int(config.config.backend.maxModelSlots))
        self.startupModelCount = max(1, advertised.count)
        // KV budget derives its ceiling from the unified 90% cap + activation
        // reserve (UnifiedMemoryCap). It ALSO honors the operator-configured
        // `memory_reserve_gb` — the same reserve the model LOAD gate applies
        // (loadReserveBytes = max(configReserve, physical − cap)) — so runtime KV
        // can't grow into memory the operator explicitly reserved once a model is
        // loaded. No-op when the configured reserve is ≤ the cap's implied reserve.
        // The activation reserve is resolved for the advertised serving set
        // (measured per-model floors; env raise-only above them) and re-pushed
        // via refreshActivationReserve() whenever that set changes, so the
        // runtime KV gate and the load gate always carve the same reserve.
        self.kvBudget = kvBudgetForTesting ?? GlobalKVCacheBudget(
            activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
                modelIDs: Array(advertised.keys)),
            configReserveBytes: Self.memoryReserveBytes(forGiB: config.config.provider.memoryReserveGB))
        self.powerAssertion = InferencePowerAssertion(reason: "Darkbloom inference job active")
        self.preloadTaskStarted = preloadTaskStarted
        self.beforeModelLoad = beforeModelLoad
        self.liveModelHashes = config.modelHashes
        self.startupReadOnce = config.readOnce
        self.modelHashFingerprints = config.modelHashFingerprints
        // Phase-1 complete — safe to touch self.logger now.
        // Operator-visible record of the resolved floor: on a measured-only
        // set this is the model's measured floor; ANY unmeasured id (a new
        // build id included — exact match only) pins the flat default, which
        // on small boxes is the difference between serving and not.
        logger.info(
            "Activation reserve resolved to "
                + String(
                    format: "%.1f",
                    Double(
                        UnifiedMemoryCap.resolvedActivationReserveBytes(
                            modelIDs: Array(advertised.keys))) / (1024.0 * 1024.0 * 1024.0))
                + " GiB for serving set [\(advertised.keys.sorted().joined(separator: ", "))]")
        if !unsupportedModelIds.isEmpty {
            logger.warning(
                "Not advertising \(unsupportedModelIds.count) model(s) without a CBv2 adapter "
                    + "(v0.7.5 serves everything through engine v2): "
                    + unsupportedModelIds.sorted().joined(separator: ", "))
        }
        if !ineligibleModelIds.isEmpty {
            logger.error(
                "Not advertising permanently ineligible model(s): "
                    + ineligibleModelIds.sorted().joined(separator: ", "))
        }
    }

    static func memoryReserveBytes(forGiB gb: UInt64) -> UInt64 {
        let (bytes, overflow) = gb.multipliedReportingOverflow(by: bytesPerGiB)
        return overflow ? UInt64.max : bytes
    }

    // MARK: - Model Slot

    internal static let schedulerMaxConcurrent = 24
    internal static let schedulerPendingTimeout: Duration = .seconds(120)
    internal static let schedulerDefaultMaxTokens = SlotSizingSnapshot.defaultOutputTokens

    /// Infer the reasoning parser format from the model's `model_type`
    /// (read from config.json at scan time). Used to auto-select the
    /// parser when the consumer doesn't specify one.
    static func inferReasoningParser(for modelType: String?) -> ReasoningParserFormat {
        guard let type = modelType?.lowercased() else { return .qwen3 }
        if type == "gpt_oss" { return .harmony }
        // Muse Glimmer's framed channels are split natively
        // (`MuseGlimmerChannelSplitter`); no think-tag parser may reread them.
        if MuseGlimmerModelPolicy.isModelType(type) { return .none }
        if type.hasPrefix("gemma") || type == "diffusion_gemma" { return .gemma4 }
        if type.hasPrefix("qwen") { return .qwen3 }
        if type.hasPrefix("deepseek") { return .deepseekR1 }
        // Safe default: qwen3's <think> parser handles the most common format.
        return .qwen3
    }

    internal struct ModelSlot {
        /// ContinuousBatchingV2 bridge — the ONE engine this slot serves
        /// through (v0.7.5): every chat request routes here; there is no
        /// legacy scheduler on the slot anymore. Construction failure means
        /// the slot never exists (`ensureModelLoaded` unloads + 503s).
        let engineBundle: ProviderEngineBundle
        var engineV2: EngineV2Bridge { engineBundle.bridge }
        /// Retained for VLM vision preprocessing and liveness rebuilds; the
        /// wrapper owns the exact text tower retained by the engine.
        let modelContainer: ProviderModelContainer
        var container: MLXLMCommon.ModelContainer? { modelContainer.autoregressive }
        let tokenizer: TokenizerHandle
        /// Scheduler-free sizing facts (weights, fp16 KV rate, context) —
        /// feeds re-slicing, heartbeat fleet context, and the vision gate.
        let sizing: SlotSizingSnapshot
        /// The SHA-256 digest verified for the bytes this slot loaded: full
        /// reads before and after the container load matched, and one of the
        /// model's accepted digests when it has any. Both signed challenge
        /// fields report it, and unload drops it with the slot. Also the
        /// load-bound profile identity, retained across engine rebuilds. nil
        /// only for a model with no accepted digest whose weights could not be
        /// read. A cluster pair slot carries its pair's artifact identity instead.
        let modelArtifactSHA256: String?
        /// Separate cache eligibility; nil never removes the artifact identity.
        let cacheEligibleWeightHash: String?
        /// Vision-language model (config has `vision_config`). The container
        /// supplies vision preprocessing before multimodal EngineV2 prefill.
        let isVLM: Bool
        /// Model type (e.g. "gemma"), captured at load. Authoritative for the
        /// reasoning-parser choice for as long as the model can serve — read
        /// this, NOT `advertisedModels[id]`, which goes nil in the hard-swap
        /// drop window while the slot is still resident (a Gemma build would
        /// otherwise fall back to the qwen3 parser and leak <think> tokens).
        let modelType: String?
        /// Opaque MTP drafter handle bound to this slot's engine, nil when
        /// speculative decoding is off or no drafter resolved. Type-erased on
        /// purpose: the concrete drafter type lives in MLXLLM and ProviderCore
        /// must not depend on it (wrap a non-Sendable drafter in a small
        /// `@unchecked Sendable` holder — the handle exists ONLY to pin
        /// lifetime; nothing ever calls through it). Sendable-constrained so
        /// `ModelSlot` keeps its implicit Sendable conformance. The SLOT owns
        /// the drafter (plan D5): it is released with the target in
        /// `unloadModel` (before the cache purge), and it is never scanned,
        /// advertised, weight-hashed, or attested — its resident footprint is
        /// accounted via the sizing snapshot's `auxiliaryWeightBytes` fold
        /// instead.
        var mtpDrafter: (any AnyObject & Sendable)? {
            engineBundle.hasAssistant ? engineBundle : nil
        }
        var lastInferenceAt: ContinuousClock.Instant
        /// When this slot's model was loaded. A load also sets
        /// `lastInferenceAt`, so it defaults to that; a replacement of the
        /// same load (an MTP upgrade, a wedge rebuild) keeps the original's.
        /// The regrow's LRU breaks an exact tie by it (the most recently
        /// loaded goes first).
        let loadedAt: ContinuousClock.Instant

        init(
            engineBundle: ProviderEngineBundle,
            container: MLXLMCommon.ModelContainer,
            tokenizer: TokenizerHandle,
            sizing: SlotSizingSnapshot,
            modelArtifactSHA256: String? = nil,
            cacheEligibleWeightHash: String? = nil,
            isVLM: Bool,
            modelType: String?,
            lastInferenceAt: ContinuousClock.Instant,
            loadedAt: ContinuousClock.Instant? = nil
        ) {
            self.init(engineBundle: engineBundle, modelContainer: .autoregressive(container),
                tokenizer: tokenizer, sizing: sizing, modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash,
                isVLM: isVLM, modelType: modelType, lastInferenceAt: lastInferenceAt, loadedAt: loadedAt)
        }

        init(
            engineBundle: ProviderEngineBundle,
            modelContainer: ProviderModelContainer,
            tokenizer: TokenizerHandle,
            sizing: SlotSizingSnapshot,
            modelArtifactSHA256: String? = nil,
            cacheEligibleWeightHash: String? = nil,
            isVLM: Bool,
            modelType: String?,
            lastInferenceAt: ContinuousClock.Instant,
            loadedAt: ContinuousClock.Instant? = nil
        ) {
            self.engineBundle = engineBundle
            self.modelContainer = modelContainer
            self.tokenizer = tokenizer
            self.sizing = sizing
            self.modelArtifactSHA256 = modelArtifactSHA256
            self.cacheEligibleWeightHash = cacheEligibleWeightHash
            self.isVLM = isVLM
            self.modelType = modelType
            self.lastInferenceAt = lastInferenceAt
            self.loadedAt = loadedAt ?? lastInferenceAt
        }

        /// Compatibility initializer for existing target-only test seams.
        init(
            engineV2: EngineV2Bridge,
            container: MLXLMCommon.ModelContainer,
            tokenizer: TokenizerHandle,
            sizing: SlotSizingSnapshot,
            modelArtifactSHA256: String? = nil,
            cacheEligibleWeightHash: String? = nil,
            isVLM: Bool,
            modelType: String?,
            mtpDrafter: (any AnyObject & Sendable)? = nil,
            lastInferenceAt: ContinuousClock.Instant
        ) {
            self.init(
                engineBundle: ProviderEngineBundle(
                    bridge: engineV2,
                    assistant: nil,
                    assistantBytes: 0,
                    mtpArtifact: nil,
                    mtpStatus: .disabled(.configDisabled, configured: false),
                    pinnedAssistant: mtpDrafter),
                container: container,
                tokenizer: tokenizer,
                sizing: sizing,
                modelArtifactSHA256: modelArtifactSHA256,
                cacheEligibleWeightHash: cacheEligibleWeightHash,
                isVLM: isVLM,
                modelType: modelType,
                lastInferenceAt: lastInferenceAt)
        }

        /// Per-slot memory gate for VLM media decode and generation KV against
        /// the shared `GlobalKVCacheBudget`.
        func visionGate(kvBudget: GlobalKVCacheBudget?) -> VisionMemoryGate {
            VisionMemoryGate(
                kvBudget: kvBudget,
                fp16KVBytesPerToken: sizing.fp16KVBytesPerToken,
                contextLength: sizing.maxContextLength
            )
        }
    }

    /// Requested cap, carried to final artifact/backend profile resolution.
    /// Unknown profiles retain the existing 8 ceiling; reviewed profiles can
    /// qualify up to 16. The preparation owns the effective advertised value.
    internal func engineV2MaxConcurrent(forModel modelId: String) -> Int {
        let backend = loopConfig.config.backend
        let raw = backend.engineV2MaxConcurrentByModel[modelId]
            ?? backend.engineV2MaxConcurrent
        return ServingPerformanceProfiles.requestedConcurrency(raw)
    }

    /// Legacy unknown-profile clamp retained for compatibility tests.
    internal static func clampEngineV2Concurrency(_ raw: UInt64) -> Int {
        Int(min(max(raw, 1), 8))
    }

    /// Try persistent keychain-backed SE key first; fall back to ephemeral CryptoKit key.
    /// The signer a cluster member registers with and countersigns its
    /// roster with (`darkbloom cluster member-identity`): the same key the
    /// member's loop uses.
    public static func clusterMemberSigner() -> (any AttestationSigner)? { createAttestationSigner() }

    /// The signer the pairing ceremony (S17) pins, chosen exactly as the
    /// member's attestation signer is, and whether it outlives this process:
    /// a pin is worth storing only when the next start signs with the same key.
    public static func clusterPairingSigner() -> (signer: any AttestationSigner, persistent: Bool)? {
        #if DEBUG
        if let path = DeveloperSwitch.debugSEKeyFile.value(), path.hasPrefix("/"),
           SecureEnclaveIdentity.isAvailable, let key = try? SecureEnclaveIdentity.debugPersisted(at: path) {
            return (key, true)
        }
        #endif
        if PersistentEnclaveKey.isAvailable {
            EarlierKeyRetirement.run()
            if let key = try? PersistentEnclaveKey.loadOrCreateVerified() { return (key, true) }
        }
        if let key = try? SecureEnclaveIdentity.createEphemeral() { return (key, false) }
        return nil
    }

    private static func createAttestationSigner() -> (any AttestationSigner)? {
        let log = ProviderLogger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "loop")
        #if DEBUG
        if let path = DeveloperSwitch.debugSEKeyFile.value(), path.hasPrefix("/"),
           SecureEnclaveIdentity.isAvailable {
            do { return try SecureEnclaveIdentity.debugPersisted(at: path) }
            catch { log.warning("Debug Secure Enclave key file unusable (\(error)); using the ordinary signer") }
        }
        #endif

        if PersistentEnclaveKey.isAvailable {
            // The key lives in the key epoch's keychain group; the keys earlier
            // epochs kept go first, never read.
            EarlierKeyRetirement.run()
            do {
                // loadOrCreateVerified proves the key can actually sign (and
                // auto-repairs a poisoned/locked key once) before we commit to
                // it. A key that loads but can't sign would otherwise fail every
                // attestation challenge silently and pin the box untrusted.
                let key = try PersistentEnclaveKey.loadOrCreateVerified()
                log.info("Using persistent keychain-backed Secure Enclave key for attestation")
                return key
            } catch {
                log.warning("Persistent SE key unavailable or unusable (\(error)), falling back to ephemeral")
            }
        }

        do {
            return try SecureEnclaveIdentity.createEphemeral()
        } catch {
            log.warning("Ephemeral SE identity also unavailable: \(error)")
            return nil
        }
    }

    // MARK: - Companion files
    //
    // This actor is split by concern across same-module extension files. This
    // core file holds only the type declaration, stored state, init, the
    // `ModelSlot`/static config, and the nested helper types above.
    //
    //   - ProviderLoop+Serve.swift               run() loop + registration setup
    //   - ProviderLoop+InferenceHandler.swift    handleInferenceRequest + draining gates
    //   - ProviderLoop+Preload.swift             load_model preload + preload/shutdown waits
    //   - ProviderLoop+StartupPreload.swift      boot-time preload + registration readiness gate
    //   - ProviderLoop+Prefetch.swift            background prefetch + desired-models reconcile
    //   - ProviderLoop+Testing.swift             test-only seams (ProviderCoreTests)
    //   - ProviderLoop+Trust.swift               trust status persistence
    //   - ProviderLoop+MemoryProtection.swift    OOM surfacing + memory-pressure
    //   - ProviderLoop+IdleTimeout.swift         idle-timeout model unload
    //   - ProviderLoop+Capacity.swift            capacity refresh + updateAggregateCapacity
    //   - ProviderLoop+AutoUpdate.swift          background self-update + phase transitions
    //   - ProviderLoop+ModelLoading.swift        ensureModelLoaded/unload + memory admission
    //   - ProviderLoop+EngineV2.swift            ContinuousBatchingV2 slot wiring
    //   - ProviderLoop+EngineV2Liveness.swift    wedge self-recovery (drain → rebuild → swap)
    //   - ProviderLoop+Cancellation.swift        cancellation + in-flight drain
    //   - ProviderLoop+AttestationChallenge.swift attestation + APNs code challenge
    //   - ProviderLoop+LocalEndpoint.swift       unified local HTTP endpoint
    //   - ProviderLoop+SSEParser.swift           StreamChunkExtract, parseStreamChunk, encodeToolCallsForHash
    //   - ProviderLoop+ErrorMapping.swift        mapInferenceErrorToStatus
    //   - ProviderLoop+InboundDecode.swift       decodeOpenAIRequest (see InboundChatNormalization)
}

// MARK: - Import bridge

import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM
