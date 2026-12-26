import Foundation
import ProviderAppAttest

/// Camel-case shadow of `ProviderPressureSignal` for the daemon state file,
/// whose encoder/decoder apply `.convertToSnakeCase`/`.convertFromSnakeCase`
/// recursively. The protocol type's own CodingKeys are snake-case for the wire
/// codec, so decoding it directly through the state file's key strategy would
/// miss keys like `memory_pressure`.
private struct DaemonPressureCoding: Codable {
    var state: ProviderPressureState
    var drainReason: ProviderDrainReason?
    var admitAfterMs: Int64?
    var shedFraction: Double?
    var queueDepth: Int?
    var queueLimit: Int?
    var inflight: Int?
    var effectiveConcurrency: Int?
    var thermal: ProviderThermalState?
    var memoryPressure: ProviderMemoryPressure?
    var acceptingNewWork: Bool?
    var drainDeadlineMs: Int64?
    var availableSlots: Int?
    var observedAtMs: Int64?
    var seq: UInt64?

    init(_ signal: ProviderPressureSignal) {
        state = signal.state
        drainReason = signal.drainReason
        admitAfterMs = signal.admitAfterMs
        shedFraction = signal.shedFraction
        queueDepth = signal.queueDepth
        queueLimit = signal.queueLimit
        inflight = signal.inflight
        effectiveConcurrency = signal.effectiveConcurrency
        thermal = signal.thermal
        memoryPressure = signal.memoryPressure
        acceptingNewWork = signal.acceptingNewWork
        drainDeadlineMs = signal.drainDeadlineMs
        availableSlots = signal.availableSlots
        observedAtMs = signal.observedAtMs
        seq = signal.seq
    }

    var signal: ProviderPressureSignal {
        ProviderPressureSignal(
            state: state, drainReason: drainReason, admitAfterMs: admitAfterMs,
            shedFraction: shedFraction, queueDepth: queueDepth, queueLimit: queueLimit,
            inflight: inflight, effectiveConcurrency: effectiveConcurrency,
            thermal: thermal, memoryPressure: memoryPressure,
            acceptingNewWork: acceptingNewWork, drainDeadlineMs: drainDeadlineMs,
            availableSlots: availableSlots, observedAtMs: observedAtMs, seq: seq)
    }
}

// A pre-update 0.9.15 watchdog may remain alive while the new daemon starts.
// Its decoder cannot read a non-nil `autopilot` field. Publish the detailed
// snapshot under a new additive key so that reader can still validate the
// heartbeat and promote the new version. New readers also accept old files.
// Keep schema 1: liveness, identity, lifecycle and all other fields are intact.
extension DaemonState {
    enum CodingKeys: String, CodingKey {
        case schema, pid, processIdentity, version, writtenAt
        case startedAt, attestationPublicKey, trust, runtimeIntegrity, coordinatorUrl, currentModel
        case warmModels, advertisedModels, servingSelection, registeredModels
        case enabledModelsAtStart, enabledModelsAtLastSwitch, evictionExclusions, recentUnloads
        case startupPreloadPendingModels, selectedModelRecovery, lifecycle, modelSwitch
        case configPath, runtimeCapabilities, inferenceActive, runningRequests, requestWorkPending, loadTransitionActive
        case stats, system, capacity, lastModelLoadError, slots
        case connectivity, autopilot, autopilotPhase, autopilotOperation, appAttest
        case autopilotState, coordinatorConnection, addonHold, meFirst
        case pressure, pressureShedRefusals
        // The state file's snake-case coder writes `local_api_failure` and reads it back as `localApiFailure`.
        case localAPIFailure = "localApiFailure"
        case localAPIStarting = "localApiStarting"
        case bootSecurityHold
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        pid = try c.decode(Int32.self, forKey: .pid)
        processIdentity = try c.decodeIfPresent(ProcessIdentity.self, forKey: .processIdentity)
        version = try c.decode(String.self, forKey: .version)
        writtenAt = try c.decode(Double.self, forKey: .writtenAt)
        startedAt = try c.decode(Double.self, forKey: .startedAt)
        attestationPublicKey = try c.decodeIfPresent(String.self, forKey: .attestationPublicKey)
        trust = try c.decodeIfPresent(Trust.self, forKey: .trust)
        runtimeIntegrity = try c.decodeIfPresent(RuntimeIntegrity.self, forKey: .runtimeIntegrity)
        coordinatorUrl = try c.decodeIfPresent(String.self, forKey: .coordinatorUrl)
        currentModel = try c.decodeIfPresent(String.self, forKey: .currentModel)
        warmModels = try c.decode([String].self, forKey: .warmModels)
        advertisedModels = try c.decodeIfPresent([String].self, forKey: .advertisedModels)
        servingSelection = try c.decodeIfPresent([String].self, forKey: .servingSelection)
        registeredModels = try c.decodeIfPresent(RegisteredModels.self, forKey: .registeredModels)
        enabledModelsAtStart = try c.decodeIfPresent([String].self, forKey: .enabledModelsAtStart)
        enabledModelsAtLastSwitch = try c.decodeIfPresent([String].self, forKey: .enabledModelsAtLastSwitch)
        evictionExclusions = try c.decodeIfPresent([EvictionExclusion].self, forKey: .evictionExclusions)
        recentUnloads = try c.decodeIfPresent([UnloadRecord].self, forKey: .recentUnloads)
        startupPreloadPendingModels = try c.decodeIfPresent([String].self, forKey: .startupPreloadPendingModels)
        selectedModelRecovery = try c.decodeIfPresent([SelectedModelRecoveryEntry].self, forKey: .selectedModelRecovery)
        lifecycle = try c.decodeIfPresent(ProviderDrainStatus.self, forKey: .lifecycle)
        modelSwitch = try c.decodeIfPresent(ProviderModelSwitchStatus.self, forKey: .modelSwitch)
        configPath = try c.decodeIfPresent(String.self, forKey: .configPath)
        runtimeCapabilities = try c.decodeIfPresent([String].self, forKey: .runtimeCapabilities)
        inferenceActive = try c.decode(Bool.self, forKey: .inferenceActive)
        runningRequests = try c.decodeIfPresent([RunningRequest].self, forKey: .runningRequests)
        requestWorkPending = try c.decodeIfPresent(Bool.self, forKey: .requestWorkPending)
        loadTransitionActive = try c.decodeIfPresent(Bool.self, forKey: .loadTransitionActive)
        stats = try c.decode(Stats.self, forKey: .stats)
        system = try c.decodeIfPresent(SystemInfo.self, forKey: .system)
        capacity = try c.decodeIfPresent(Capacity.self, forKey: .capacity)
        lastModelLoadError = try c.decodeIfPresent(ModelLoadError.self, forKey: .lastModelLoadError)
        slots = try c.decodeIfPresent([SlotPosture].self, forKey: .slots)
        connectivity = try c.decodeIfPresent(Connectivity.self, forKey: .connectivity)
        coordinatorConnection = try c.decodeIfPresent(CoordinatorConnection.self, forKey: .coordinatorConnection)
        autopilot = try c.decodeIfPresent(ModelAutopilotSnapshot.self, forKey: .autopilotState)
            ?? c.decodeIfPresent(ModelAutopilotSnapshot.self, forKey: .autopilot)
        autopilotPhase = try c.decodeIfPresent(String.self, forKey: .autopilotPhase)
        autopilotOperation = try c.decodeIfPresent(AutopilotOperation.self, forKey: .autopilotOperation)
        appAttest = try c.decodeIfPresent(AppAttestLocalStatus.self, forKey: .appAttest)
        addonHold = try c.decodeIfPresent(AddonHoldSnapshot.self, forKey: .addonHold)
        meFirst = try c.decodeIfPresent(MeFirstSnapshot.self, forKey: .meFirst)
        localAPIFailure = try c.decodeIfPresent(LocalAPIFailure.self, forKey: .localAPIFailure)
        localAPIStarting = try c.decodeIfPresent(Bool.self, forKey: .localAPIStarting)
        bootSecurityHold = try c.decodeIfPresent([String].self, forKey: .bootSecurityHold)
        pressure = try c.decodeIfPresent(DaemonPressureCoding.self, forKey: .pressure)?.signal
        pressureShedRefusals = try c.decodeIfPresent(UInt64.self, forKey: .pressureShedRefusals)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(pid, forKey: .pid)
        try c.encodeIfPresent(processIdentity, forKey: .processIdentity)
        try c.encode(version, forKey: .version)
        try c.encode(writtenAt, forKey: .writtenAt)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(attestationPublicKey, forKey: .attestationPublicKey)
        try c.encodeIfPresent(trust, forKey: .trust)
        try c.encodeIfPresent(runtimeIntegrity, forKey: .runtimeIntegrity)
        try c.encodeIfPresent(coordinatorUrl, forKey: .coordinatorUrl)
        try c.encodeIfPresent(currentModel, forKey: .currentModel)
        try c.encode(warmModels, forKey: .warmModels)
        try c.encodeIfPresent(advertisedModels, forKey: .advertisedModels)
        try c.encodeIfPresent(servingSelection, forKey: .servingSelection)
        try c.encodeIfPresent(registeredModels, forKey: .registeredModels)
        try c.encodeIfPresent(enabledModelsAtStart, forKey: .enabledModelsAtStart)
        try c.encodeIfPresent(enabledModelsAtLastSwitch, forKey: .enabledModelsAtLastSwitch)
        try c.encodeIfPresent(evictionExclusions, forKey: .evictionExclusions)
        try c.encodeIfPresent(recentUnloads, forKey: .recentUnloads)
        try c.encodeIfPresent(startupPreloadPendingModels, forKey: .startupPreloadPendingModels)
        try c.encodeIfPresent(selectedModelRecovery, forKey: .selectedModelRecovery)
        try c.encodeIfPresent(lifecycle, forKey: .lifecycle)
        try c.encodeIfPresent(modelSwitch, forKey: .modelSwitch)
        try c.encodeIfPresent(configPath, forKey: .configPath)
        try c.encodeIfPresent(runtimeCapabilities, forKey: .runtimeCapabilities)
        try c.encode(inferenceActive, forKey: .inferenceActive)
        try c.encodeIfPresent(runningRequests, forKey: .runningRequests)
        try c.encodeIfPresent(requestWorkPending, forKey: .requestWorkPending)
        try c.encodeIfPresent(loadTransitionActive, forKey: .loadTransitionActive)
        try c.encode(stats, forKey: .stats)
        try c.encodeIfPresent(system, forKey: .system)
        try c.encodeIfPresent(capacity, forKey: .capacity)
        try c.encodeIfPresent(lastModelLoadError, forKey: .lastModelLoadError)
        try c.encodeIfPresent(slots, forKey: .slots)
        try c.encodeIfPresent(connectivity, forKey: .connectivity)
        try c.encodeIfPresent(coordinatorConnection, forKey: .coordinatorConnection)
        try c.encodeIfPresent(autopilot, forKey: .autopilotState)
        try c.encodeIfPresent(autopilotPhase, forKey: .autopilotPhase)
        try c.encodeIfPresent(autopilotOperation, forKey: .autopilotOperation)
        try c.encodeIfPresent(appAttest, forKey: .appAttest)
        try c.encodeIfPresent(addonHold, forKey: .addonHold)
        try c.encodeIfPresent(meFirst, forKey: .meFirst)
        try c.encodeIfPresent(localAPIFailure, forKey: .localAPIFailure)
        try c.encodeIfPresent(localAPIStarting, forKey: .localAPIStarting)
        try c.encodeIfPresent(bootSecurityHold, forKey: .bootSecurityHold)
        try c.encodeIfPresent(pressure.map(DaemonPressureCoding.init), forKey: .pressure)
        try c.encodeIfPresent(pressureShedRefusals, forKey: .pressureShedRefusals)
    }
}
