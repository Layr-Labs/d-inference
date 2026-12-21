import Foundation

/// Protocol 3 separates cached planning inventory from ordinary serving models. Absent snapshot means no consent; neither an empty
/// enabled_models allowlist nor an advertised build implies opt-in.
public struct ModelAutopilotSnapshot: Codable, Sendable, Equatable {
    public var protocolVersion: Int = 3
    public var active: Bool = false
    public var observeOnly: Bool = false
    public var paused: Bool = false
    public var sessionId: String?
    public var revision: String = ""
    public var selectedModels: [String] = []
    public var minIdleSeconds: Int = 60
    public var loadHistory: [ModelAutopilotLoadTiming]?
    public var lastElapsedMs: Int64?
    public var lastReleaseMs: Int64?
    public var lastLoadMs: Int64?
    public var enabled: Bool
    /// Saved consent, independent of readiness or control; nil for older snapshots.
    public var consentEnabled: Bool?
    public var cachedOnly: Bool = true
    public var minDwellSeconds: Int
    public var pinnedModels: [String]
    public var maxModelSlots: Int
    public var residentModels: [ModelAutopilotResident]
    /// Weight-only headroom while retaining ALL residents, from the load gate.
    public var freeForLoadNoEvictGb: Double?
    public var activeCommandId: String?
    public var lastCommandId: String?
    public var lastCommandStatus: ModelAutopilotStatus.State?
    /// Additive features beyond protocol 3 (`ModelAutopilotCapability` raw
    /// values). Reported only with consent; absent on older providers.
    public var capabilities: [String]?
    /// Inventory models a successful operation adopted: each is resident and
    /// keeps serving without a control lease.
    public var adoptedModels: [String]?
    /// Active placement holds; each held model is resident.
    public var heldModels: [ModelAutopilotHold]?
    /// Active exclusions (`AutopilotExclusions`): models this Mac keeps
    /// unloaded until each expiry. Reported only with consent.
    public var excludedModels: [ModelAutopilotHold]?
    /// Every condition that refuses a residency operation now, in report order
    /// (`ModelAutopilotBusyReason` raw values). Absent when not busy.
    public var busyReasons: [String]?
    /// The first of `busyReasons`.
    public var busyReason: String?
    /// Unix milliseconds since `busyReason` has been continuously observed.
    public var busySinceMs: Int64?
    /// Stuck-transition watchdog activations in this process, by transition.
    public var transitionStalls: [ModelAutopilotTransitionStall]?
    /// Room for Autopilot downloads; only with `inventory_downloads`.
    public var downloadStorage: ModelAutopilotDownloadStorage?
    /// `false` while a controller must place no other model on this Mac; it still plans for the models resident
    /// here. Reported only with consent, never `true`: absent is plannable, as from every older provider.
    public var plannable: Bool?
    /// Why `plannable` is `false` (`ModelAutopilotUnplannableReason` raw value); absent otherwise.
    public var unplannableReason: String?

    public init(enabled: Bool, consentEnabled: Bool? = nil, minDwellSeconds: Int = 1_800, pinnedModels: [String] = [],
                maxModelSlots: Int = 1, residentModels: [ModelAutopilotResident] = [],
                freeForLoadNoEvictGb: Double? = nil, activeCommandId: String? = nil,
                lastCommandId: String? = nil, lastCommandStatus: ModelAutopilotStatus.State? = nil) {
        self.enabled = enabled
        self.consentEnabled = consentEnabled
        self.minDwellSeconds = minDwellSeconds
        self.pinnedModels = pinnedModels
        self.maxModelSlots = maxModelSlots
        self.residentModels = residentModels
        self.freeForLoadNoEvictGb = freeForLoadNoEvictGb
        self.activeCommandId = activeCommandId
        self.lastCommandId = lastCommandId
        self.lastCommandStatus = lastCommandStatus
    }

    enum CodingKeys: String, CodingKey {
        case active, paused, revision
        case observeOnly = "observe_only"
        case sessionId = "session_id", selectedModels = "selected_models", minIdleSeconds = "min_idle_seconds"
        case loadHistory = "load_history"
        case lastElapsedMs = "last_elapsed_ms", lastReleaseMs = "last_release_ms", lastLoadMs = "last_load_ms"
        case protocolVersion = "protocol", enabled
        case consentEnabled = "consent_enabled"
        case cachedOnly = "cached_only", minDwellSeconds = "min_dwell_seconds"
        case pinnedModels = "pinned_models", maxModelSlots = "max_model_slots"
        case residentModels = "resident_models", freeForLoadNoEvictGb = "free_for_load_no_evict_gb"
        case activeCommandId = "active_command_id", lastCommandId = "last_command_id"
        case lastCommandStatus = "last_command_status"
        case capabilities, adoptedModels = "adopted_models", heldModels = "held_models"
        case excludedModels = "excluded_models"
        case busyReasons = "busy_reasons", busyReason = "busy_reason", busySinceMs = "busy_since_ms"
        case transitionStalls = "transition_stalls"
        case downloadStorage = "download_storage"
        case plannable, unplannableReason = "unplannable_reason"
    }
}

/// Closed vocabulary of `ModelAutopilotSnapshot.unplannableReason`.
public enum ModelAutopilotUnplannableReason: String, CaseIterable, Sendable {
    /// This process applied a shipping profile at start and loads no model but the one it was decided for
    /// (`SDKFeatureDefaults.shippingProfileRefusal`).
    case shippingProfile = "shipping_profile"
}

/// Closed vocabulary of `ModelAutopilotSnapshot.capabilities`.
public enum ModelAutopilotCapability: String, CaseIterable, Sendable {
    /// A succeeded operation's cached inventory target keeps serving after the
    /// lease ends, and is reported in `adopted_models`.
    case inventoryAdoption = "inventory_adoption"
    /// `hold_seconds` protects the loaded target from LRU eviction and idle
    /// unload, and active holds are reported in `held_models`.
    case placementHolds = "placement_holds"
    /// `busy_reason(s)`, `busy_since_ms`, `transition_stalls` and the
    /// `provider_busy` status `detail` are reported.
    case busyReasons = "busy_reasons"
    /// Downloads are on (`[backend.autopilot_downloads]`, the default): a
    /// `prefetch_model` for a build outside ordinary serving downloads it into
    /// the Autopilot set (`AutopilotDownloadRefusal` codes on refusal), and
    /// `download_storage` reports the room for downloads.
    case inventoryDownloads = "inventory_downloads"
    /// `exclude_seconds` keeps an operation's unloaded models off this Mac
    /// until each expiry (at most a day): no implicit load brings them back,
    /// every model list leaves them out while not resident, and active
    /// exclusions are reported in `excluded_models`.
    case placementExclusions = "placement_exclusions"
}

/// Free disk, the reserve and the operator's caps for Autopilot downloads, in
/// bytes. Usage counts the builds Autopilot downloaded that are still on disk.
public struct ModelAutopilotDownloadStorage: Codable, Sendable, Equatable {
    /// Free bytes for important usage on the model cache volume; 0 when unknown.
    public var diskFreeBytes: Int64
    /// Bytes a download must leave free.
    public var reserveBytes: Int64
    public var usedBytes: Int64
    public var usedModels: Int
    /// The storage cap; absent when the operator set none.
    public var limitBytes: Int64?
    /// The model cap; absent when the operator set none.
    public var limitModels: Int?

    public init(diskFreeBytes: Int64, reserveBytes: Int64, usedBytes: Int64, usedModels: Int,
                limitBytes: Int64? = nil, limitModels: Int? = nil) {
        self.diskFreeBytes = diskFreeBytes
        self.reserveBytes = reserveBytes
        self.usedBytes = usedBytes
        self.usedModels = usedModels
        self.limitBytes = limitBytes
        self.limitModels = limitModels
    }

    enum CodingKeys: String, CodingKey {
        case diskFreeBytes = "disk_free_bytes", reserveBytes = "reserve_bytes", usedBytes = "used_bytes"
        case usedModels = "used_models", limitBytes = "limit_bytes", limitModels = "limit_models"
    }
}

public struct ModelAutopilotHold: Codable, Sendable, Equatable {
    public var modelId: String
    /// Unix milliseconds at which the hold ends.
    public var expiresAtMs: Int64
    public init(modelId: String, expiresAtMs: Int64) {
        self.modelId = modelId
        self.expiresAtMs = expiresAtMs
    }
    enum CodingKeys: String, CodingKey {
        case modelId = "model_id", expiresAtMs = "expires_at_ms"
    }
}

public struct ModelAutopilotTransitionStall: Codable, Sendable, Equatable {
    /// `ModelAutopilotTransition` raw value.
    public var transition: String
    /// Monotonic per provider process.
    public var count: UInt64
    /// Age of the most recent stalled occurrence when the watchdog acted.
    public var lastAgeMs: Int64
    public init(transition: String, count: UInt64, lastAgeMs: Int64) {
        self.transition = transition
        self.count = count
        self.lastAgeMs = lastAgeMs
    }
    enum CodingKeys: String, CodingKey {
        case transition, count, lastAgeMs = "last_age_ms"
    }
}

public struct ModelAutopilotResident: Codable, Sendable, Equatable {
    public var modelId: String
    public var residentSeconds: Int
    public var idleSeconds: Int
    /// Scanner-padded load estimate; NOT extra free memory or throughput.
    public var weightsGb: Double
    /// Actual slot weight ownership in GiB, the only victim reclaim credit.
    public var residentGb: Double?
    public init(modelId: String, residentSeconds: Int, idleSeconds: Int, weightsGb: Double,
                residentGb: Double? = nil) {
        self.modelId = modelId
        self.residentSeconds = residentSeconds
        self.idleSeconds = idleSeconds
        self.weightsGb = weightsGb
        self.residentGb = residentGb
    }
    enum CodingKeys: String, CodingKey {
        case modelId = "model_id", residentSeconds = "resident_seconds"
        case idleSeconds = "idle_seconds", weightsGb = "weights_gb"
        case residentGb = "resident_gb"
    }
}

public struct ModelAutopilotCommand: Codable, Sendable, Equatable {
    public var reason: String?
    public var sessionId: String
    public var revision: String
    public var commandId: String
    public var loadModelId: String?
    public var unloadModelIds: [String]
    public var expectedResidentModels: [String]
    public var expiresAtMs: Int64
    public var leaseSeconds: Int
    /// Placement hold on the loaded target, `0...86_400` seconds. Absent or
    /// zero records none; older coordinators omit it.
    public var holdSeconds: Int?
    /// Exclusion for the unloaded models, `0...86_400` seconds
    /// (`AutopilotExclusions`). Absent or zero records none; older
    /// coordinators omit it.
    public var excludeSeconds: Int?

    public init(commandId: String, loadModelId: String? = nil, unloadModelIds: [String] = [],
                expectedResidentModels: [String] = [], expiresAtMs: Int64, leaseSeconds: Int = 1_800, sessionId: String = "", revision: String = "",
                holdSeconds: Int? = nil, excludeSeconds: Int? = nil) {
        self.sessionId = sessionId
        self.revision = revision
        self.commandId = commandId
        self.loadModelId = loadModelId
        self.unloadModelIds = unloadModelIds
        self.expectedResidentModels = expectedResidentModels
        self.expiresAtMs = expiresAtMs
        self.leaseSeconds = leaseSeconds
        self.holdSeconds = holdSeconds
        self.excludeSeconds = excludeSeconds
    }
    enum CodingKeys: String, CodingKey {
        case reason
        case sessionId = "session_id", revision
        case commandId = "command_id", loadModelId = "load_model_id"
        case unloadModelIds = "unload_model_ids", expectedResidentModels = "expected_resident_models"
        case expiresAtMs = "expires_at_ms", leaseSeconds = "lease_seconds"
        case holdSeconds = "hold_seconds"
        case excludeSeconds = "exclude_seconds"
    }
}

public struct ModelAutopilotStatus: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case started, succeeded, failed }
    public var commandId: String
    public var status: State
    public var error: String?
    /// With `provider_busy`, the first `ModelAutopilotBusyReason`.
    public var detail: String?
    public var modelAutopilot: ModelAutopilotSnapshot
    public init(commandId: String, status: State, error: String? = nil, detail: String? = nil,
                modelAutopilot: ModelAutopilotSnapshot) {
        self.commandId = commandId
        self.status = status
        self.error = error
        self.detail = detail
        self.modelAutopilot = modelAutopilot
    }
    enum CodingKeys: String, CodingKey {
        case commandId = "command_id", status, error, detail
        case modelAutopilot = "model_autopilot"
    }
}

public struct ModelAutopilotControl: Codable, Sendable, Equatable {
    public var sessionId: String
    public var revision: String
    public var enabled: Bool
    public var observeOnly: Bool
    public var expiresAtMs: Int64
    public init(sessionId: String, revision: String, enabled: Bool, expiresAtMs: Int64, observeOnly: Bool = false) {
        self.sessionId = sessionId; self.revision = revision
        self.enabled = enabled; self.expiresAtMs = expiresAtMs
        self.observeOnly = observeOnly
    }
    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id", revision, enabled, expiresAtMs = "expires_at_ms"
        case observeOnly = "observe_only"
    }
}
public struct ModelAutopilotLoadTiming: Codable, Sendable, Equatable {
    public var modelId: String
    public var loadMs: Int64
    public var measuredAtMs: Int64
    public var weightHash: String
    public init(modelId: String, loadMs: Int64, measuredAtMs: Int64, weightHash: String = "") {
        self.weightHash = weightHash
        self.modelId = modelId; self.loadMs = loadMs; self.measuredAtMs = measuredAtMs
    }
    enum CodingKeys: String, CodingKey {
        case modelId = "model_id", loadMs = "load_ms", measuredAtMs = "measured_at_ms", weightHash = "weight_hash"
    }
}
