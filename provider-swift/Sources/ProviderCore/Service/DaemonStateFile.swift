import Foundation
import ProviderAppAttest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Snapshot of the running provider daemon's state, written periodically to a
/// small JSON file so the `status` / `doctor` CLI commands can show live state
/// and — critically — the coordinator's latest `trust_status` reason, which is
/// otherwise only logged.
///
/// The daemon assembles this data every heartbeat and writes it atomically,
/// allowing read-only status inspection even while asleep or wedged. Lifecycle
/// commands use a separate owner-only, process-identity-bound mailbox.
public struct DaemonState: Codable, Sendable, Equatable {
    public static let currentSchema = 1

    public var schema: Int
    public var pid: Int32
    /// The provider's kernel process identity (pid + start time) at the moment
    /// this state was written. The watchdog cross-checks a live PID's start
    /// time against this before treating it as the provider — a PID the kernel
    /// has since reused (e.g. by a manual `darkbloom update`) must NOT be
    /// force-killed as a stale lock owner. Optional for backward compatibility
    /// with state files written before this field existed.
    public var processIdentity: ProcessIdentity?
    public var version: String
    public var writtenAt: Double // epoch seconds; staleness check
    public var startedAt: Double // epoch seconds; uptime
    /// Public key of the exact `AttestationSigner` this daemon uses for
    /// registration and challenges. `doctor` uses this value to correlate the
    /// running daemon with the coordinator's public attestation feed; it must
    /// never load or create a second key to guess the daemon's identity.
    /// Optional so state files written by older daemons continue to decode.
    public var attestationPublicKey: String?
    public var trust: Trust?
    /// The coordinator's most recent `runtime_status{verified:false}` --
    /// otherwise only logged. Cleared when connection authorization is
    /// cleared, or ages out on read (see `StatusCommand.runtimeIntegrityStatusLine`).
    /// Optional so state files written before this field existed keep
    /// decoding.
    public var runtimeIntegrity: RuntimeIntegrity?
    /// Coordinator whose live trust status is recorded; a different CLI config
    /// must not use it to offer removal of another enrollment.
    public var coordinatorUrl: String?
    public var currentModel: String?
    public var warmModels: [String]
    /// The daemon's ACTUAL advertised set (post CLI overrides, family and
    /// memory filters) — doctor's serving-set floor basis when fresh.
    /// Optional so state files from older daemons continue to decode.
    public var advertisedModels: [String]?
    /// The ordinary serving selection: what the daemon started with, live
    /// switches and declared successor builds. Autopilot adoptions and
    /// lease-published inventory are not in it. The config's
    /// `enabled_models` applies to it only at a (re)start. Nil for older
    /// daemons.
    public var servingSelection: [String]?
    /// What the live coordinator registration carries (`ProviderState.registeredModels`).
    /// Nil while no registration is live, and for older daemons.
    public var registeredModels: RegisteredModels?

    /// Only `models` get requests. `autopilotInventory` is what Autopilot may load.
    public struct RegisteredModels: Codable, Sendable, Equatable {
        public var models: [String]
        public var autopilotInventory: [String]
        public init(models: [String], autopilotInventory: [String]) {
            self.models = models
            self.autopilotInventory = autopilotInventory
        }
    }
    /// The config's `enabled_models` when this daemon started. `status`
    /// compares it with the saved filter, which applies only at a start.
    /// Nil for older daemons.
    public var enabledModelsAtStart: [String]?
    /// The `enabled_models` the last committed `darkbloom switch` saved and
    /// applied; `status` compares the saved filter with it instead of the
    /// start's. Nil until a switch commits, and for older daemons.
    public var enabledModelsAtLastSwitch: [String]?
    /// Resident models no load can evict now, each with every reason
    /// (`ProviderLoop.evictionExclusions`). Nil for older daemons.
    public var evictionExclusions: [EvictionExclusion]?
    /// The latest unloads this daemon completed, oldest first (at most `ProviderLoop.recentUnloadLimit`), each with its
    /// `ResidencyUnloadCause`, so `status` can say why an advertised model is not warm. Nil before the first unload
    /// and for older daemons.
    public var recentUnloads: [UnloadRecord]?
    /// Remaining startup preload plan, including the candidate currently
    /// loading. nil means an older daemon did not report this field.
    public var startupPreloadPendingModels: [String]?
    /// Selected models the daemon keeps trying to load, with the next check
    /// and what blocked the last one. Nil when none waits or for older daemons.
    public var selectedModelRecovery: [SelectedModelRecoveryEntry]?
    public var lifecycle: ProviderDrainStatus?
    public var modelSwitch: ProviderModelSwitchStatus?
    public var configPath: String?
    public var runtimeCapabilities: [String]?
    public var inferenceActive: Bool
    /// The answers the engines are writing now, longest first
    /// (`RunningRequestProgressTracker`): `status` lists them, because the
    /// served and token counters move only when an answer finishes. Empty
    /// when none runs; nil for older daemons.
    public var runningRequests: [RunningRequest]?
    /// Accepted or queued work, including local-endpoint requests that have
    /// not begun decoding. Nil for older daemon state files.
    public var requestWorkPending: Bool?
    /// Written directly from the loop even before backend capacity exists,
    /// so doctor can defer a verdict during pre-registration preload.
    public var loadTransitionActive: Bool?
    public var stats: Stats
    public var system: SystemInfo?
    public var capacity: Capacity?
    public var lastModelLoadError: ModelLoadError?
    /// Per-slot KV-backend and MTP posture, one entry per model this daemon
    /// has an engine for, plus one synthetic entry for a model whose load
    /// FAILED (`kvBackend == nil`, `loadError != nil`) — a refused explicit
    /// paged request builds no engine at all, so absence is the only other
    /// evidence and inferring a fault from absence is guesswork.
    ///
    /// OPTIONAL, deliberately, and for the same reason as
    /// `BackendSlotCapacity.kvBackend`: nil ⇒ NOT REPORTED (a state file
    /// written by a pre-0.8.0 daemon), which a reader must render as
    /// UNKNOWN and never as "no slots". An empty array means the daemon
    /// reported and has nothing loaded.
    public var slots: [SlotPosture]?
    public var connectivity: Connectivity?
    /// The live coordinator connection: whether it is up and since when.
    /// Lets `status`/`doctor` tell "connected but not authorized" from
    /// "disconnected". Nil for older daemons.
    public var coordinatorConnection: CoordinatorConnection?
    /// The daemon's last local App Attest observation (launch session, boot
    /// time, key state, stalled Apple call). Diagnostic only; optional so
    /// older daemons' files keep decoding.
    public var autopilot: ModelAutopilotSnapshot?
    public var autopilotPhase: String?
    public var autopilotOperation: AutopilotOperation?

    public struct AutopilotOperation: Codable, Sendable, Equatable {
        public var reason: String
        public var target: String?
        public var releasing: [String]
        public var elapsedMs: Int64?
        public init(reason: String, target: String?, releasing: [String], elapsedMs: Int64?) {
            self.reason=reason; self.target=target; self.releasing=releasing; self.elapsedMs=elapsedMs
        }
    }
    public var appAttest: AppAttestLocalStatus?
    /// Add-on holds of a provider serving the add-on socket; nil for older
    /// or standalone providers (`darkbloom addon` requires it).
    public var addonHold: AddonHoldSnapshot?
    /// Me first: whether Darkbloom work is paused for the owner, and until
    /// when. Nil while me first is off, and for older daemons.
    public var meFirst: MeFirstSnapshot?
    /// Latest pressure/drain snapshot (`pressure_signals` feature); omitted
    /// with the switch off so the daemon state file stays unchanged.
    public var pressure: ProviderPressureSignal?
    /// New coordinator requests refused early by the pressure shedding gate.
    public var pressureShedRefusals: UInt64?
    /// The local API this provider was asked to open beside Darkbloom and
    /// couldn't, so `status` and `local` say why instead of reading its
    /// absence as "Darkbloom network only". Nil while it listens or there is
    /// none, and for older daemons.
    public var localAPIFailure: LocalAPIFailure?
    /// True while this provider still checks its models and opens its local
    /// API only behind that (`RegistrationRead`), so `status`, `doctor` and
    /// `local` don't read its absence as "Darkbloom network only". Nil
    /// otherwise, and for older daemons.
    public var localAPIStarting: Bool?
    /// While this service holds Darkbloom serving off for boot security, the
    /// refusals it holds for (`BootSecurityIssue.Kind` raw values, from its
    /// own checks). Nil otherwise, and for older daemons.
    public var bootSecurityHold: [String]?
    /// This daemon's own serving-volume reading in words safe to show and upload
    /// (`ServingVolumeCheck.redactedRefusal` of its own loaded images): whether its
    /// executable or a library it loaded runs off the internal disk, and the class of
    /// that volume, never a path or a volume name. `status` and `doctor` run in their
    /// own process, maybe from another copy, so they explain the coordinator's
    /// `serving_volume_off_internal_disk` with this. Nil when every image is on the
    /// internal disk, and for older daemons.
    public var servingVolumeRefusal: String?

    public struct LocalAPIFailure: Codable, Sendable, Equatable {
        public var host: String
        public var port: UInt16
        /// Another program listens on the port (`EADDRINUSE`).
        public var portInUse: Bool
        /// What the system answered, for any other failure.
        public var reason: String?

        public init(host: String, port: UInt16, portInUse: Bool, reason: String? = nil) {
            self.host = host
            self.port = port
            self.portInUse = portInUse
            self.reason = reason
        }
    }

    public struct Trust: Codable, Sendable, Equatable {
        public var trustLevel: String
        public var status: String
        public var reason: String
        public var receivedAt: Double
        public var authorization: ProviderAuthorizationStatus?
        public init(trustLevel: String, status: String, reason: String, receivedAt: Double,
                    authorization: ProviderAuthorizationStatus? = nil) {
            self.trustLevel = trustLevel
            self.status = status
            self.reason = reason
            self.receivedAt = receivedAt
            self.authorization = authorization
        }
    }

    /// The coordinator's runtime-hash verdict for this connection, recorded
    /// so `status`/`doctor` can show "excluded from routing" and the fix
    /// without waiting on the logs.
    public struct RuntimeIntegrity: Codable, Sendable, Equatable {
        public var status: String
        public var mismatchCount: Int
        public var mismatches: [RuntimeMismatch]
        public var receivedAt: Double
        public init(status: String, mismatchCount: Int, mismatches: [RuntimeMismatch], receivedAt: Double) {
            self.status = status
            self.mismatchCount = mismatchCount
            self.mismatches = mismatches
            self.receivedAt = receivedAt
        }
    }

    public struct Stats: Codable, Sendable, Equatable {
        public var requestsServed: UInt64
        public var tokensGenerated: UInt64
        public var usageGaps: UInt64
        /// Nil on older runtimes; all prompt tokens including prefix-cache hits.
        public var promptTokensProcessed: UInt64?
        public var cachedInputTokens: UInt64?
        public var reasoningTokens: UInt64?
        /// Served requests that ended early: a coordinator cancel, a dropped
        /// connection or the provider's own cancel (forced stop, shutdown,
        /// add-on hold) stopped them after output had gone out. Included in
        /// `requestsServed`; `darkbloom status` says which of them the
        /// coordinator pays for. Nil on older runtimes.
        public var cancellationsPartialComplete: UInt64?
        /// The same requests by what stopped them. Nil on older runtimes.
        public var endedEarly: EndedEarlyCounts?
        /// Planned requests served without the prompt cache because an earlier
        /// tool call's arguments carry a null. Nil on older runtimes.
        public var promptCacheSkippedToolCallNull: UInt64?
        /// The same for a Gemma tool union rendered as its typed member. Nil on
        /// older runtimes.
        public var promptCacheSkippedToolUnionType: UInt64?
        /// The same for a GPT-OSS tool declaration rendered as written. Nil on
        /// older runtimes.
        public var promptCacheSkippedToolRawSchema: UInt64?
        /// The same for a release build's request whose cache scope arrived
        /// only in the clear frame, not sealed. Nil on older runtimes.
        public var promptCacheSkippedUnsealedScope: UInt64?
        public init(requestsServed: UInt64 = 0, tokensGenerated: UInt64 = 0, usageGaps: UInt64 = 0, promptTokensProcessed: UInt64? = nil, cachedInputTokens: UInt64? = nil, reasoningTokens: UInt64? = nil, cancellationsPartialComplete: UInt64? = nil, endedEarly: EndedEarlyCounts? = nil, promptCacheSkippedToolCallNull: UInt64? = nil, promptCacheSkippedToolUnionType: UInt64? = nil, promptCacheSkippedToolRawSchema: UInt64? = nil, promptCacheSkippedUnsealedScope: UInt64? = nil) {
            self.requestsServed = requestsServed
            self.tokensGenerated = tokensGenerated
            self.usageGaps = usageGaps
            self.promptTokensProcessed = promptTokensProcessed
            self.cachedInputTokens = cachedInputTokens
            self.reasoningTokens = reasoningTokens
            self.cancellationsPartialComplete = cancellationsPartialComplete
            self.endedEarly = endedEarly
            self.promptCacheSkippedToolCallNull = promptCacheSkippedToolCallNull
            self.promptCacheSkippedToolUnionType = promptCacheSkippedToolUnionType
            self.promptCacheSkippedToolRawSchema = promptCacheSkippedToolRawSchema
            self.promptCacheSkippedUnsealedScope = promptCacheSkippedUnsealedScope
        }
    }

    public struct SystemInfo: Codable, Sendable, Equatable {
        public var memoryPressure: Double
        public var cpuUsage: Double
        public var thermalState: String
        public init(memoryPressure: Double, cpuUsage: Double, thermalState: String) {
            self.memoryPressure = memoryPressure
            self.cpuUsage = cpuUsage
            self.thermalState = thermalState
        }
    }

    public struct Capacity: Codable, Sendable, Equatable {
        /// Absent on older daemons; never infer zero activity from absence.
        public var modelActivity: [ModelActivity]?
        public var activityObservedAt: Double?
        public var totalMemoryGb: Double
        public var gpuMemoryActiveGb: Double
        /// Live MLX GPU cache (buffer pool) memory. Optional for backward
        /// compatibility with state files written before this field existed; the
        /// model-fit diagnostic subtracts it so `doctor` exactly mirrors
        /// `ProviderLoop.availableMemoryGb()` even when the OS-available reading
        /// is unavailable.
        public var gpuMemoryCacheGb: Double?
        /// Live no-eviction load figures; nil for older daemon snapshots.
        public var loadUsableGb: Double?
        public var loadHeadroomGb: Double?
        /// Eviction-aware model-weight allowance for request-time cold loads.
        public var freeForLoadGb: Double?
        /// A backend slot is transitioning, so current load memory is not a
        /// stable idle verdict. Nil for older daemon snapshots.
        public var loadTransitionActive: Bool?
        public init(totalMemoryGb: Double, gpuMemoryActiveGb: Double, gpuMemoryCacheGb: Double? = nil,
                    loadUsableGb: Double? = nil, loadHeadroomGb: Double? = nil,
                    freeForLoadGb: Double? = nil, loadTransitionActive: Bool? = nil,
                    modelActivity: [ModelActivity]? = nil, activityObservedAt: Double? = nil) {
            self.modelActivity = modelActivity
            self.activityObservedAt = activityObservedAt
            self.totalMemoryGb = totalMemoryGb
            self.gpuMemoryActiveGb = gpuMemoryActiveGb
            self.gpuMemoryCacheGb = gpuMemoryCacheGb
            self.loadUsableGb = loadUsableGb
            self.loadHeadroomGb = loadHeadroomGb
            self.freeForLoadGb = freeForLoadGb
            self.loadTransitionActive = loadTransitionActive
        }
    }

    public struct ModelLoadError: Codable, Sendable, Equatable {
        public var model: String
        public var message: String
        public var at: Double
        public init(model: String, message: String, at: Double) {
            self.model = model
            self.message = message
            self.at = at
        }
    }

    /// One unload decision: the model, its `ResidencyUnloadCause` raw value, and when (epoch seconds).
    public struct UnloadRecord: Codable, Sendable, Equatable {
        public var model: String
        public var cause: String
        public var at: Double
        public init(model: String, cause: String, at: Double) {
            self.model = model
            self.cause = cause
            self.at = at
        }
    }

    /// A resident model the load gates cannot evict, and why.
    public struct EvictionExclusion: Codable, Sendable, Equatable {
        public var model: String
        public var residentGb: Double
        /// `autopilot_pin`, `autopilot_hold`, `requests_in_flight`,
        /// `local_request`, `unloading` or `assistant_upgrade`.
        public var reasons: [String]
        /// Unix milliseconds at which an Autopilot placement hold ends.
        public var holdExpiresAtMs: Int64?
        public var requestsInFlight: Int?
        /// Served through an Autopilot adoption, outside the serving selection.
        public var adoptedByAutopilot: Bool?
        public init(model: String, residentGb: Double, reasons: [String], holdExpiresAtMs: Int64? = nil,
                    requestsInFlight: Int? = nil, adoptedByAutopilot: Bool? = nil) {
            self.model = model
            self.residentGb = residentGb
            self.reasons = reasons
            self.holdExpiresAtMs = holdExpiresAtMs
            self.requestsInFlight = requestsInFlight
            self.adoptedByAutopilot = adoptedByAutopilot
        }
    }

    /// One loaded (or refused) slot's serving posture, as the daemon
    /// observed it at `writtenAt`. Everything here is a RESOLVED fact plus
    /// the request it was resolved from, because during a staged paged
    /// rollout "what did you ask for" and "what are you serving" are
    /// different questions and only the pair answers "is this box on
    /// paged?".
    public struct SlotPosture: Codable, Sendable, Equatable {
        public var model: String
        /// The KV backend the engine was ACTUALLY built with
        /// (`EngineV2Bridge.kvBackendKind.rawValue`: "paged" |
        /// "contiguous"). nil ⇒ no engine exists — either the load failed
        /// (see `loadError`) or the slot vanished between the capacity
        /// refresh and this write.
        public var kvBackend: String?
        /// What the daemon's OWN config asked for, after per-model
        /// override resolution: "auto" | "paged" | "contiguous"
        /// (`EngineV2KVBackendPolicy.parseSelection`). Recorded here rather
        /// than re-parsed by the CLI so a `provider.toml` edited after the
        /// daemon started cannot manufacture a phantom mismatch.
        public var kvBackendRequested: String
        /// WHY the engine degraded away from the backend it was asked for —
        /// `EngineV2Bridge.kvBackendFallbackReason` verbatim ("kill_switch",
        /// "crash_loop_guard", "kernel_preflight: …", "physical_capacity: …",
        /// "ineligible: …", "pool_construction_capacity: …",
        /// "invalid_dtype: …"). nil ⇒ no degrade. The same pair the
        /// heartbeat reports fleet-side (`kv_backend` +
        /// `kv_backend_fallback_reason`), mirrored here so the box-side
        /// `status`/`doctor` can answer "why contiguous?" without the
        /// coordinator. Optional and absent in pre-guard state files.
        public var kvBackendFallbackReason: String?
        /// Effective live/complete-checkpoint precision, not requested config.
        /// Nil live precision identifies an older snapshot; nil checkpoint
        /// precision on a current snapshot means no complete store is active.
        public var kvQuantization: String?
        public var kvCheckpointQuantization: String?
        public var checkpointBackendLayout: String?
        /// MTP was configured for this slot (a drafter was requested).
        public var mtpEnabled: Bool
        /// MTP is actually producing drafts. `mtpEnabled && !mtpActive`, or
        /// `mtpActive` with a reason present, is the INERT state: the slot
        /// looks healthy, charges full drafter residency and emits zero
        /// drafts.
        public var mtpActive: Bool
        /// `MTPFallbackReason.rawValue` whenever MTP is not productively
        /// running — including `inert_kv_unsupported`, which is the
        /// enabled-but-inert case and is NOT a load failure.
        public var mtpInactiveReason: String?
        /// Verbatim `DaemonState.ModelLoadError.message` when this entry
        /// exists BECAUSE a load failed. Non-nil ⇒ the slot is not serving.
        public var loadError: String?
        /// The slot's SSD prefix-cache status exactly as the heartbeat reports
        /// it (`PrefixCacheModelStatus` raw values): state, closed reason and
        /// the typed cause behind an error. Absent in older state files.
        public var prefixCacheState: String?
        public var prefixCacheReason: String?
        public var prefixCacheDetail: String?

        public init(
            model: String,
            kvBackend: String? = nil,
            kvBackendRequested: String = "auto",
            kvBackendFallbackReason: String? = nil,
            kvQuantization: String? = nil,
            kvCheckpointQuantization: String? = nil,
            checkpointBackendLayout: String? = nil,
            mtpEnabled: Bool = false,
            mtpActive: Bool = false,
            mtpInactiveReason: String? = nil,
            loadError: String? = nil,
            prefixCache: PrefixCacheModelStatus? = nil
        ) {
            self.model = model
            self.kvBackend = kvBackend
            self.kvBackendRequested = kvBackendRequested
            self.kvBackendFallbackReason = kvBackendFallbackReason
            self.kvQuantization = kvQuantization
            self.kvCheckpointQuantization = kvCheckpointQuantization
            self.checkpointBackendLayout = checkpointBackendLayout
            self.mtpEnabled = mtpEnabled
            self.mtpActive = mtpActive
            self.mtpInactiveReason = mtpInactiveReason
            self.loadError = loadError
            self.prefixCacheState = prefixCache?.state.rawValue
            self.prefixCacheReason = prefixCache?.reason.rawValue
            self.prefixCacheDetail = prefixCache?.detail?.rawValue
        }
    }

    public struct Connectivity: Codable, Sendable, Equatable {
        public var reconnectCount: Int
        public var lastError: String?
        public init(reconnectCount: Int, lastError: String?) {
            self.reconnectCount = reconnectCount
            self.lastError = lastError
        }
    }

    public struct CoordinatorConnection: Codable, Sendable, Equatable {
        public var connected: Bool
        /// Epoch seconds when the connection last came up or went down;
        /// failed reconnect attempts while it is down keep it.
        public var since: Double
        /// Registrations this process has completed, including the first.
        public var connections: Int
        /// Epoch seconds when the coordinator last sent this connection an
        /// inference request; nil before the first.
        public var lastRequestAt: Double?
        /// While disconnected: why the last coordinator TLS handshake was
        /// refused (`CoordinatorServerPin.Evaluation.refusalReason`), nil when
        /// it was not. `status` and `doctor` explain it (`ServingReadiness`).
        public var certificateRefusal: String?
        public init(connected: Bool, since: Double, connections: Int, lastRequestAt: Double? = nil,
                    certificateRefusal: String? = nil) {
            self.connected = connected
            self.since = since
            self.connections = connections
            self.lastRequestAt = lastRequestAt
            self.certificateRefusal = certificateRefusal
        }
    }

    public init(
        schema: Int = DaemonState.currentSchema,
        pid: Int32,
        processIdentity: ProcessIdentity? = nil,
        version: String,
        writtenAt: Double,
        startedAt: Double,
        attestationPublicKey: String? = nil,
        trust: Trust? = nil,
        runtimeIntegrity: RuntimeIntegrity? = nil,
        coordinatorURL: String? = nil,
        currentModel: String? = nil,
        warmModels: [String] = [],
        advertisedModels: [String]? = nil,
        servingSelection: [String]? = nil,
        registeredModels: RegisteredModels? = nil,
        enabledModelsAtStart: [String]? = nil,
        enabledModelsAtLastSwitch: [String]? = nil,
        evictionExclusions: [EvictionExclusion]? = nil,
        startupPreloadPendingModels: [String]? = nil,
        selectedModelRecovery: [SelectedModelRecoveryEntry]? = nil,
        inferenceActive: Bool = false,
        runningRequests: [RunningRequest]? = nil,
        requestWorkPending: Bool? = nil,
        loadTransitionActive: Bool? = nil,
        lifecycle: ProviderDrainStatus? = nil,
        modelSwitch: ProviderModelSwitchStatus? = nil,
        configPath: String? = nil,
        runtimeCapabilities: [String]? = nil,
        stats: Stats = Stats(),
        system: SystemInfo? = nil,
        capacity: Capacity? = nil,
        lastModelLoadError: ModelLoadError? = nil,
        slots: [SlotPosture]? = nil,
        connectivity: Connectivity? = nil,
        coordinatorConnection: CoordinatorConnection? = nil,
        appAttest: AppAttestLocalStatus? = nil,
        autopilot: ModelAutopilotSnapshot? = nil,
        autopilotPhase: String? = nil,
        autopilotOperation: AutopilotOperation? = nil,
        addonHold: AddonHoldSnapshot? = nil,
        meFirst: MeFirstSnapshot? = nil,
        localAPIFailure: LocalAPIFailure? = nil,
        bootSecurityHold: [String]? = nil,
        servingVolumeRefusal: String? = nil,
        pressure: ProviderPressureSignal? = nil,
        pressureShedRefusals: UInt64? = nil
    ) {
        self.pressure = pressure
        self.pressureShedRefusals = pressureShedRefusals
        self.servingVolumeRefusal = servingVolumeRefusal
        self.addonHold = addonHold
        self.meFirst = meFirst
        self.localAPIFailure = localAPIFailure
        self.bootSecurityHold = bootSecurityHold
        self.schema = schema
        self.pid = pid
        self.processIdentity = processIdentity
        self.version = version
        self.writtenAt = writtenAt
        self.startedAt = startedAt
        self.attestationPublicKey = attestationPublicKey
        self.trust = trust
        self.runtimeIntegrity = runtimeIntegrity
        self.coordinatorUrl = coordinatorURL
        self.currentModel = currentModel
        self.warmModels = warmModels
        self.advertisedModels = advertisedModels
        self.servingSelection = servingSelection
        self.registeredModels = registeredModels
        self.enabledModelsAtStart = enabledModelsAtStart
        self.enabledModelsAtLastSwitch = enabledModelsAtLastSwitch
        self.evictionExclusions = evictionExclusions
        self.startupPreloadPendingModels = startupPreloadPendingModels
        self.selectedModelRecovery = selectedModelRecovery
        self.lifecycle = lifecycle
        self.modelSwitch = modelSwitch
        self.configPath = configPath
        self.runtimeCapabilities = runtimeCapabilities
        self.inferenceActive = inferenceActive
        self.runningRequests = runningRequests
        self.requestWorkPending = requestWorkPending
        self.loadTransitionActive = loadTransitionActive
        self.stats = stats
        self.system = system
        self.capacity = capacity
        self.lastModelLoadError = lastModelLoadError
        self.slots = slots
        self.connectivity = connectivity
        self.coordinatorConnection = coordinatorConnection
        self.autopilot = autopilot
        self.autopilotPhase = autopilotPhase
        self.autopilotOperation = autopilotOperation
        self.appAttest = appAttest
    }

    // MARK: - Reader helpers

    public func ageSeconds(now: Double) -> Double { max(0, now - writtenAt) }

    /// Live fields are stale if the snapshot is older than 90s — many write
    /// cycles (the daemon rewrites every ~half-heartbeat), so this comfortably
    /// distinguishes "running" from "wedged". A stale-but-present file still
    /// carries useful last-known trust.
    public static let maxFutureClockSkewSeconds: Double = 30

    public func isStale(
        now: Double, maxAge: Double = 90, maxFutureSkew: Double = DaemonState.maxFutureClockSkewSeconds
    ) -> Bool {
        !writtenAt.isFinite || !now.isFinite || writtenAt - now > maxFutureSkew || now - writtenAt > maxAge
    }

    public func hasValidHeartbeatTimestamps(
        now: Double, maxFutureSkew: Double = DaemonState.maxFutureClockSkewSeconds
    ) -> Bool {
        now.isFinite && writtenAt.isFinite && startedAt.isFinite
            && writtenAt - now <= maxFutureSkew && startedAt - now <= maxFutureSkew
    }

    public func uptimeSeconds(now: Double) -> Double { max(0, now - startedAt) }
}

/// Joins the daemon's LIVE per-slot observations with its own KV-backend
/// config and its last model-load failure into the `DaemonState.slots`
/// inventory the `status`/`doctor` CLI renders.
///
/// The join exists because an explicitly requested paged backend that
/// cannot be built now REFUSES (`EngineV2ProductionError.pagedUnavailable`)
/// instead of degrading, so the failure builds no engine and leaves no live
/// slot behind. Without the synthetic error entry the only remaining
/// evidence would be the model's ABSENCE, and a diagnostic that infers a
/// fault from absence cannot distinguish "paged was refused" from "nobody
/// asked for that model".
///
/// Pure and static so the join rule is testable without a daemon.
public enum DaemonSlotPostureBuilder {
    /// One slot the daemon currently holds an engine for.
    public struct LiveSlot: Sendable, Equatable {
        public let model: String
        /// `EngineV2Bridge.kvBackendKind.rawValue` — the RESOLVED kind.
        public let kvBackend: String
        /// `EngineV2Bridge.kvBackendFallbackReason` — WHY the resolved kind
        /// differs from the request, nil when it does not (see
        /// `SlotPosture.kvBackendFallbackReason`).
        public let kvBackendFallbackReason: String?
        public let kvQuantization: String?
        public let kvCheckpointQuantization: String?
        public let checkpointBackendLayout: String?
        public let mtpEnabled: Bool
        public let mtpActive: Bool
        public let mtpInactiveReason: String?
        /// The heartbeat's SSD prefix-cache status for this slot.
        public let prefixCache: PrefixCacheModelStatus?

        public init(
            model: String,
            kvBackend: String,
            kvBackendFallbackReason: String? = nil,
            kvQuantization: String? = nil,
            kvCheckpointQuantization: String? = nil,
            checkpointBackendLayout: String? = nil,
            mtpEnabled: Bool,
            mtpActive: Bool,
            mtpInactiveReason: String?,
            prefixCache: PrefixCacheModelStatus? = nil
        ) {
            self.model = model
            self.kvBackend = kvBackend
            self.kvBackendFallbackReason = kvBackendFallbackReason
            self.kvQuantization = kvQuantization
            self.kvCheckpointQuantization = kvCheckpointQuantization
            self.checkpointBackendLayout = checkpointBackendLayout
            self.mtpEnabled = mtpEnabled
            self.mtpActive = mtpActive
            self.mtpInactiveReason = mtpInactiveReason
            self.prefixCache = prefixCache
        }
    }

    /// How long the synthetic failed-slot entry outlives its failure without
    /// a fresh one. One hour — the daemon's DEFAULT idle-unload horizon
    /// (`idle_timeout_mins`): past it, every REAL slot from the failure's
    /// era has been unloaded and rebuilt on demand anyway, so a failure
    /// older than that horizon describes a previous era of the box, not its
    /// current posture — history for the logs, not a live-looking
    /// `NOT SERVING` row in `status`/`doctor`. Deliberately wedge-scale, not
    /// stale-scale (`KVBackendPosture.staleAfterSeconds` is ~10 s): a
    /// genuinely failed slot must not flap out of `doctor` between two
    /// commands of the same debugging session, and any retry of the load
    /// refreshes `at` (`recordModelLoadError`), keeping a PERSISTENT failure
    /// visible for as long as it actually recurs.
    ///
    /// This constant is the FLOOR; the effective horizon follows the
    /// CONFIGURED idle timeout — see ``failureMaxAge(idleTimeoutMins:)``.
    public static let failureMaxAgeSeconds: Double = 3_600

    /// The effective failed-slot expiry horizon for a box's configured
    /// idle-unload timeout. The whole rationale for expiring by age is "the
    /// idle-unload horizon has passed, so no real slot from the failure's
    /// era survives" — a fixed 3600 s only implements that for the DEFAULT
    /// configuration:
    ///
    ///   * `idle_timeout_mins = 0` (idle unload disabled): nil — there is no
    ///     era boundary, slots live until an operator acts, so the failure
    ///     row only clears via a live slot, config removal, or a fresh
    ///     outcome. Expiring it by age would hide a real failure on exactly
    ///     the box configured to never forget its slots.
    ///   * above 60 min: use it — a box that keeps slots for 4 h keeps its
    ///     failure evidence for 4 h.
    ///   * at or below 60 min: keep the one-hour floor. The wedge-scale
    ///     rationale above still holds — a 5-minute idle timeout must not
    ///     make a genuine failure flap out of `doctor` mid-debugging-session.
    public static func failureMaxAge(idleTimeoutMins: UInt64) -> Double? {
        guard idleTimeoutMins > 0 else { return nil }
        return max(Double(idleTimeoutMins) * 60, failureMaxAgeSeconds)
    }

    /// `live` slots first (sorted by model id), then at most one synthetic
    /// entry for `lastModelLoadError` — and only while that failure is
    /// CURRENT, all three of:
    ///
    ///   * the model has no live slot (a model that failed once and then
    ///     loaded is serving);
    ///   * the model is still in the daemon's desired set (`desiredModels`;
    ///     nil ⇒ unconstrained — an empty `enabled_models` serves anything,
    ///     so membership proves nothing there). An operator who removed the
    ///     model resolved the failure the other way, and a row that outlives
    ///     the config that produced it reports `NOT SERVING` forever for a
    ///     model nobody wants served;
    ///   * the failure is younger than `failureMaxAge` (the caller passes
    ///     ``failureMaxAge(idleTimeoutMins:)`` for its configured idle
    ///     timeout; nil ⇒ no expiry by age — idle unload disabled).
    public static func build(
        live: [LiveSlot],
        requestedGlobal: String,
        requestedByModel: [String: String],
        lastModelLoadError: DaemonState.ModelLoadError?,
        desiredModels: Set<String>? = nil,
        failureMaxAge: Double? = failureMaxAgeSeconds,
        now: Double = Date().timeIntervalSince1970
    ) -> [DaemonState.SlotPosture] {
        func requested(_ modelID: String) -> String {
            EngineV2KVBackendPolicy.parseSelection(
                global: requestedGlobal, byModel: requestedByModel, modelID: modelID
            ).selection.rawValue
        }
        var out = live.sorted { $0.model < $1.model }.map {
            DaemonState.SlotPosture(
                model: $0.model,
                kvBackend: $0.kvBackend,
                kvBackendRequested: requested($0.model),
                kvBackendFallbackReason: $0.kvBackendFallbackReason,
                kvQuantization: $0.kvQuantization,
                kvCheckpointQuantization: $0.kvCheckpointQuantization,
                checkpointBackendLayout: $0.checkpointBackendLayout,
                mtpEnabled: $0.mtpEnabled,
                mtpActive: $0.mtpActive,
                mtpInactiveReason: $0.mtpInactiveReason,
                prefixCache: $0.prefixCache)
        }
        if let failure = lastModelLoadError,
            !live.contains(where: { $0.model == failure.model }),
            desiredModels.map({ $0.contains(failure.model) }) ?? true,
            failureMaxAge.map({ now - failure.at <= $0 }) ?? true
        {
            out.append(
                DaemonState.SlotPosture(
                    model: failure.model,
                    kvBackend: nil,
                    kvBackendRequested: requested(failure.model),
                    loadError: failure.message))
        }
        return out
    }
}

/// Reports whether a process with the given PID is currently alive.
public func daemonProcessAlive(pid: Int32) -> Bool {
    pid > 0 && kill(pid, 0) == 0
}

/// Reads/writes the daemon state file at `~/.darkbloom/daemon-state.json`
/// (`LocationOverride.daemonStateFile` moves it).
public enum DaemonStateFile {
    public static func path() -> URL {
        if let override = LocationOverride.daemonStateFile.value() {
            return URL(fileURLWithPath: override)
        }
        return path(for: .current)
    }

    /// The state file of a build environment's install. `doctor` reads the
    /// other environment's file to see whether that provider is serving.
    public static func path(for environment: BuildEnvironment) -> URL {
        environment.installDirectory().appendingPathComponent("daemon-state.json")
    }

    /// Built once. `write` runs on a ~2 s tick for the life of the daemon, and
    /// a fresh `JSONEncoder` per call is pure allocation for a configuration
    /// that never changes. `.sortedKeys` is deliberately NOT set: nothing
    /// diffs this file, no signature covers it, and stable key order costs a
    /// sort of every key on every tick.
    private static let sharedEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    private static let sharedDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    /// Atomically writes the snapshot. Best-effort: write failures are swallowed
    /// (diagnostics must never crash the serving daemon).
    ///
    /// `createDirectory(withIntermediateDirectories: true)` stays on the write
    /// path deliberately. Memoizing it would save one mkdir that returns
    /// EEXIST — nothing, next to the atomic write beside it — in exchange for
    /// a lock, a mutable global, and a daemon that stops persisting state for
    /// the rest of its life if anything ever removes the directory underneath
    /// it. Keep the syscall.
    ///
    /// Moving the write off the caller's actor is the change with real value
    /// here and is deliberately NOT attempted: it is a concurrency change to
    /// the path `status`, `doctor` and the watchdog all read.
    @discardableResult
    public static func write(_ state: DaemonState, to url: URL = DaemonStateFile.path()) -> Bool {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try sharedEncoder.encode(state)
            // .atomic writes to a temp file then renames — a reader never sees a
            // half-written file.
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            // State file is a diagnostic aid, not critical.
            return false
        }
    }

    /// Reads the snapshot, or nil if absent / unreadable / wrong schema.
    public static func read(from url: URL = DaemonStateFile.path()) -> DaemonState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let state = try? sharedDecoder.decode(DaemonState.self, from: data) else { return nil }
        guard state.schema == DaemonState.currentSchema else { return nil }
        return state
    }
}
