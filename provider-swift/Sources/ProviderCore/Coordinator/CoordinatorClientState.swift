// CoordinatorClient shared state: atomic provider stats + provider state, and
// the small Sendable concurrency primitives (unfair lock, pong tracker,
// session recorder, atomic).

import Foundation
import Network
#if canImport(os)
import os
#endif

// MARK: - Shared State

public final class AtomicProviderStats: Sendable {
    private let _requestsServed = ManagedAtomic<UInt64>(0)
    private let _tokensGenerated = ManagedAtomic<UInt64>(0)
    private let _promptTokensProcessed = ManagedAtomic<UInt64>(0)
    private let _cachedInputTokens = ManagedAtomic<UInt64>(0)
    private let _reasoningTokens = ManagedAtomic<UInt64>(0)
    private let _cancellationsReceived = ManagedAtomic<UInt64>(0)
    private let _cancellationsBeforeOutput = ManagedAtomic<UInt64>(0)
    private let _cancellationsPartialComplete = ManagedAtomic<UInt64>(0)
    private let _generationErrorsAfterOutput = ManagedAtomic<UInt64>(0)
    private let _chunkEncryptionErrors = ManagedAtomic<UInt64>(0)
    private let _streamClosedWithoutTerminal = ManagedAtomic<UInt64>(0)
    private let _cancelDuringModelLoad = ManagedAtomic<UInt64>(0)
    // Count of completed requests whose usage chunk was missing/zero. Surfaced
    // in the daemon state file so `doctor` can flag a billing under-count.
    private let _usageGaps = ManagedAtomic<UInt64>(0)
    // Profiler cancel-stage counters (slice 2). Bumped at the cancel sites
    // from the request's `RequestProfileBuilder`; reported on the heartbeat
    // as cumulative, delta-merged by the coordinator.
    private let _cancelStagePreAcceptTotal = ManagedAtomic<UInt64>(0)
    private let _cancelStagePreEngineTotal = ManagedAtomic<UInt64>(0)
    private let _cancelStagePrefillTotal = ManagedAtomic<UInt64>(0)
    private let _cancelStageDecodeTotal = ManagedAtomic<UInt64>(0)
    private let _cancelStagePostTerminalTotal = ManagedAtomic<UInt64>(0)
    private let _tokensAfterCancelTotal = ManagedAtomic<UInt64>(0)
    private let _cancelAbortNsSum = ManagedAtomic<UInt64>(0)
    // Local to `darkbloom status`: the requests that ended early, by cause
    // (`cancellationsPartialComplete` is their total).
    private let _endedEarly = LockedEndedEarlyCounts()
    // Local to `darkbloom status`: planned requests served without the prompt
    // cache because their tool-call history carries a null argument
    // (`ToolCallHistoryNullCache`).
    private let _promptCacheSkippedToolCallNull = ManagedAtomic<UInt64>(0)
    // The same for a Gemma tool union rendered as its typed member
    // (`GemmaToolUnionTypeCache`).
    private let _promptCacheSkippedToolUnionType = ManagedAtomic<UInt64>(0)
    // The same for a GPT-OSS tool declaration rendered as written
    // (`GPTOSSToolSchemaCache`).
    private let _promptCacheSkippedToolRawSchema = ManagedAtomic<UInt64>(0)
    // The same for a release build's request whose cache scope arrived only
    // in the clear frame (`SealedCacheScopeRequirement`).
    private let _promptCacheSkippedUnsealedScope = ManagedAtomic<UInt64>(0)

    public init() {}

    public var cancelStagePreAcceptTotal: UInt64 { _cancelStagePreAcceptTotal.load() }
    public var cancelStagePreEngineTotal: UInt64 { _cancelStagePreEngineTotal.load() }
    public var cancelStagePrefillTotal: UInt64 { _cancelStagePrefillTotal.load() }
    public var cancelStageDecodeTotal: UInt64 { _cancelStageDecodeTotal.load() }
    public var cancelStagePostTerminalTotal: UInt64 { _cancelStagePostTerminalTotal.load() }
    public var tokensAfterCancelTotal: UInt64 { _tokensAfterCancelTotal.load() }
    public var cancelAbortNsSum: UInt64 { _cancelAbortNsSum.load() }

    /// Bump the cumulative counter for the lifecycle stage a cancel landed in.
    public func incrementCancelStage(_ stage: CancelStage) {
        switch stage {
        case .preAccept: _cancelStagePreAcceptTotal.add(1)
        case .preEngine: _cancelStagePreEngineTotal.add(1)
        case .prefill: _cancelStagePrefillTotal.add(1)
        case .decode: _cancelStageDecodeTotal.add(1)
        case .postTerminal: _cancelStagePostTerminalTotal.add(1)
        case .none, .other: break
        }
    }

    public func addTokensAfterCancel(_ count: UInt64) {
        _tokensAfterCancelTotal.add(count)
    }

    public func addCancelAbortNs(_ ns: UInt64) {
        _cancelAbortNsSum.add(ns)
    }

    public var requestsServed: UInt64 {
        get { _requestsServed.load() }
        set { _requestsServed.store(newValue) }
    }

    public var tokensGenerated: UInt64 {
        get { _tokensGenerated.load() }
        set { _tokensGenerated.store(newValue) }
    }

    public var usageGaps: UInt64 {
        get { _usageGaps.load() }
        set { _usageGaps.store(newValue) }
    }

    public var cancellationsReceived: UInt64 {
        get { _cancellationsReceived.load() }
        set { _cancellationsReceived.store(newValue) }
    }

    public var cancellationsBeforeOutput: UInt64 {
        get { _cancellationsBeforeOutput.load() }
        set { _cancellationsBeforeOutput.store(newValue) }
    }

    public var cancellationsPartialComplete: UInt64 {
        get { _cancellationsPartialComplete.load() }
        set { _cancellationsPartialComplete.store(newValue) }
    }

    public var generationErrorsAfterOutput: UInt64 {
        get { _generationErrorsAfterOutput.load() }
        set { _generationErrorsAfterOutput.store(newValue) }
    }

    public var chunkEncryptionErrors: UInt64 {
        get { _chunkEncryptionErrors.load() }
        set { _chunkEncryptionErrors.store(newValue) }
    }

    public var streamClosedWithoutTerminal: UInt64 {
        get { _streamClosedWithoutTerminal.load() }
        set { _streamClosedWithoutTerminal.store(newValue) }
    }

    public var cancelDuringModelLoad: UInt64 {
        get { _cancelDuringModelLoad.load() }
        set { _cancelDuringModelLoad.store(newValue) }
    }

    public func incrementRequestsServed() {
        _requestsServed.add(1)
    }

    /// Includes cached prompt tokens; output usage already contains reasoning.
    public var promptTokensProcessed: UInt64 { _promptTokensProcessed.load() }

    public func addPromptTokensProcessed(_ count: UInt64) {
        _promptTokensProcessed.add(count)
    }

    public var cachedInputTokens: UInt64 { _cachedInputTokens.load() }
    public var reasoningTokens: UInt64 { _reasoningTokens.load() }
    public func addCachedInputTokens(_ count: UInt64) { _cachedInputTokens.add(count) }
    public func addReasoningTokens(_ count: UInt64) { _reasoningTokens.add(count) }

    public func addTokensGenerated(_ count: UInt64) {
        _tokensGenerated.add(count)
    }

    public func incrementUsageGaps() {
        _usageGaps.add(1)
    }

    public func incrementCancellationsReceived() {
        _cancellationsReceived.add(1)
    }

    public func incrementCancellationsBeforeOutput() {
        _cancellationsBeforeOutput.add(1)
    }

    public func incrementCancellationsPartialComplete() {
        _cancellationsPartialComplete.add(1)
    }

    /// A served request ended early: counted in `cancellationsPartialComplete`
    /// and, by `cause`, in `endedEarly`.
    public func recordEndedEarly(_ cause: InferenceEarlyEndCause) {
        _endedEarly.add(cause)
        _cancellationsPartialComplete.add(1)
    }

    public var endedEarly: EndedEarlyCounts { _endedEarly.counts }

    public var promptCacheSkippedToolCallNull: UInt64 { _promptCacheSkippedToolCallNull.load() }

    public func incrementPromptCacheSkippedToolCallNull() {
        _promptCacheSkippedToolCallNull.add(1)
    }

    public var promptCacheSkippedToolUnionType: UInt64 { _promptCacheSkippedToolUnionType.load() }

    public func incrementPromptCacheSkippedToolUnionType() {
        _promptCacheSkippedToolUnionType.add(1)
    }

    public var promptCacheSkippedToolRawSchema: UInt64 { _promptCacheSkippedToolRawSchema.load() }

    public func incrementPromptCacheSkippedToolRawSchema() {
        _promptCacheSkippedToolRawSchema.add(1)
    }

    public var promptCacheSkippedUnsealedScope: UInt64 { _promptCacheSkippedUnsealedScope.load() }

    public func incrementPromptCacheSkippedUnsealedScope() {
        _promptCacheSkippedUnsealedScope.add(1)
    }

    public func incrementGenerationErrorsAfterOutput() {
        _generationErrorsAfterOutput.add(1)
    }

    public func incrementChunkEncryptionErrors() {
        _chunkEncryptionErrors.add(1)
    }

    public func incrementStreamClosedWithoutTerminal() {
        _streamClosedWithoutTerminal.add(1)
    }

    public func incrementCancelDuringModelLoad() {
        _cancelDuringModelLoad.add(1)
    }

    public func snapshot() -> ProviderStats {
        ProviderStats(
            requestsServed: requestsServed,
            tokensGenerated: tokensGenerated,
            cancellationsReceived: cancellationsReceived,
            cancellationsBeforeOutput: cancellationsBeforeOutput,
            cancellationsPartialComplete: cancellationsPartialComplete,
            generationErrorsAfterOutput: generationErrorsAfterOutput,
            chunkEncryptionErrors: chunkEncryptionErrors,
            streamClosedWithoutTerminal: streamClosedWithoutTerminal,
            cancelDuringModelLoad: cancelDuringModelLoad,
            usageGaps: usageGaps,
            cancelStagePreAcceptTotal: cancelStagePreAcceptTotal,
            cancelStagePreEngineTotal: cancelStagePreEngineTotal,
            cancelStagePrefillTotal: cancelStagePrefillTotal,
            cancelStageDecodeTotal: cancelStageDecodeTotal,
            cancelStagePostTerminalTotal: cancelStagePostTerminalTotal,
            tokensAfterCancelTotal: tokensAfterCancelTotal,
            cancelAbortNsSum: cancelAbortNsSum
        )
    }
}

/// Lock-backed snapshot of shared mutable state
/// accessed from both the heartbeat tick and the main event loop.
public final class ProviderState: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var _inferenceActive: Bool = false
    private var _currentModel: String? = nil
    private var _warmModels: [String] = []
    private var _currentModelHash: String? = nil
    private var _backendCapacity: BackendCapacity? = nil
    private var _modelAutopilot: ModelAutopilotSnapshot? = nil
    private var _autopilotInventory: [ModelInfo]? = nil
    private var _registeredAutopilotInventoryIDs: Set<String>? = nil
    private var _registeredModelIDs: Set<String>? = nil
    private var _capacityModelAutopilot: ModelAutopilotSnapshot? = nil
    private var _prefixCacheV2Sources: [String: any DurablePrefixCacheEvidenceSource] = [:]
    private var _prefixCacheMemorySources: [String: ResidentPrefixCacheEvidence] = [:]
    private var _prefixCacheStatuses: [PrefixCacheModelStatus] = []
    private var _prefixCacheRuntimeIdentityAvailable = true
    private var _prefixCacheAdvertisementCoalescer = PrefixCacheAdvertisementCoalescer.fromProcessEnvironment
    private var _publishedCapacity: BackendCapacity? = nil
    private var _capacitySeq: UInt64 = 0
    private var _refusingNewWork = false
    private var _refusingNewWorkForGood = false
    private var _ownerPausesPublic = false
    private var _memoryProtectionRefuses: (@Sendable () -> Bool)? = nil
    private var _busy: ProviderBusy? = nil
    private var _pressure: ProviderPressureSignal? = nil
    private var _pressureProtocol: Int? = nil
    private var _pressureShedRefusals: UInt64 = 0
    private var _resumableRequests: [String] = []
    private var _modelAdmissionDrains: Set<String> = []
    private var _memberPairSlotModel: String? = nil

    /// Bounded per-(model, warm/cold, prompt-bucket, batch-bucket) end-to-end
    /// TTFT statistics from completed real requests, fed by the ProviderLoop's
    /// streaming path and read without an actor hop by the quote path. Lives here
    /// because ProviderState is the one object both the loop actor and the
    /// CoordinatorClient actor already share without an actor hop.
    public let ttftTracker = TTFTQuantileTracker()

    public init() {}

    public var inferenceActive: Bool {
        get { lock.withLock { _inferenceActive } }
        set { lock.withLock { _inferenceActive = newValue } }
    }

    public var currentModel: String? {
        get { lock.withLock { _currentModel } }
        set { lock.withLock { _currentModel = newValue } }
    }

    public var warmModels: [String] {
        get { lock.withLock { _warmModels } }
        set { lock.withLock { _warmModels = newValue } }
    }

    public var currentModelHash: String? {
        get { lock.withLock { _currentModelHash } }
        set { lock.withLock { _currentModelHash = newValue } }
    }

    /// One Autopilot state and the inventory built with it. A registration
    /// reads both at once, so its inventory always matches the
    /// `selected_models` it is filtered by.
    func publishModelAutopilot(_ snapshot: ModelAutopilotSnapshot, inventory: [ModelInfo]) {
        lock.withLock {
            _modelAutopilot = snapshot
            _autopilotInventory = inventory
        }
    }

    var modelAutopilotRegistration: (snapshot: ModelAutopilotSnapshot?, inventory: [ModelInfo]?) {
        lock.withLock { (_modelAutopilot, _autopilotInventory) }
    }

    /// Autopilot inventory IDs the last registration actually carried; nil
    /// before the first.
    var registeredAutopilotInventoryIDs: Set<String>? {
        get { lock.withLock { _registeredAutopilotInventoryIDs } }
        set { lock.withLock { _registeredAutopilotInventoryIDs = newValue } }
    }

    /// The ordinary model IDs the coordinator on the live connection was
    /// told about: the `register.models` sent on it, plus each written
    /// `models_update`, replaced by an accepted `models_replace`. The
    /// coordinator routes only these. Nil while no registration is live.
    var registeredModelIDs: Set<String>? {
        get { lock.withLock { _registeredModelIDs } }
        set { lock.withLock { _registeredModelIDs = newValue } }
    }

    /// `models_update` merges into the registered set; it never starts one.
    func noteModelsUpdateWritten(_ ids: [String]) {
        lock.withLock { _registeredModelIDs?.formUnion(ids) }
    }

    /// What the live registration carries, for the daemon state file.
    var registeredModels: DaemonState.RegisteredModels? {
        lock.withLock {
            _registeredModelIDs.map {
                DaemonState.RegisteredModels(models: $0.sorted(),
                    autopilotInventory: (_registeredAutopilotInventoryIDs ?? []).sorted())
            }
        }
    }

    public var modelAutopilot: ModelAutopilotSnapshot? {
        get { lock.withLock { _modelAutopilot } }
        set { lock.withLock { _modelAutopilot = newValue } }
    }

    public var backendCapacity: BackendCapacity? {
        get { lock.withLock { _backendCapacity } }
        set { lock.withLock { _backendCapacity = newValue } }
    }

    /// Publish the matching residency/capacity pair. A terminal command must
    /// never ride an older capacity payload merely because a heartbeat races
    /// the asynchronous rebuild.
    public func setModelAutopilotCapacity(_ capacity: BackendCapacity, snapshot: ModelAutopilotSnapshot?) {
        lock.withLock {
            _backendCapacity = capacity
            _capacityModelAutopilot = snapshot
        }
    }

    public func modelAutopilotHeartbeat() -> (BackendCapacity?, ModelAutopilotSnapshot?) {
        lock.withLock {
            let snapshot = _modelAutopilot?.activeCommandId != nil ? _modelAutopilot : _capacityModelAutopilot
            var capacity = _backendCapacity
            if snapshot?.activeCommandId != nil, var fenced = capacity {
                for index in fenced.slots.indices { fenced.slots[index].state = "reloading" }
                capacity = fenced
            }
            return (stampHeartbeatCapacityLocked(capacity), snapshot)
        }
    }

    /// Mirror of the ProviderLoop's "refuse new work" windows (update drain,
    /// shutdown) for the quote path, which runs on the CoordinatorClient and
    /// must not hop to the loop actor to learn what the live gate would do.
    /// The loop writes it at the same transitions that flip its own gates, so
    /// quotes and admissions refuse in the same windows.
    public var refusingNewWork: Bool {
        get { lock.withLock { _refusingNewWork } }
        set { lock.withLock { _refusingNewWork = newValue || _refusingNewWorkForGood } }
    }

    /// The mirror stays refusing for the rest of the process, whatever a later
    /// resume writes (a boot-settings refusal found before connecting). Kept in
    /// the mirror itself, so the quote and heartbeat paths refuse too.
    public func refuseNewWorkForGood() {
        lock.withLock {
            _refusingNewWorkForGood = true
            _refusingNewWork = true
        }
    }

    /// Mirror of the loop's owner pause (`ProviderLoop+MeFirst`): Darkbloom
    /// work is refused while local work is admitted, so it is kept apart
    /// from `refusingNewWork`, which closes local admission too.
    public var ownerPausesPublic: Bool {
        get { lock.withLock { _ownerPausesPublic } }
        set { lock.withLock { _ownerPausesPublic = newValue } }
    }

    /// Whether the memory protection refuses new Darkbloom work right now
    /// (`rejectIfOOMContainment`). The heartbeat asks the gate itself, so the
    /// two cannot disagree. nil where nothing is reported: protection off, its
    /// heartbeat switch off, or a cluster member.
    var memoryProtectionRefuses: (@Sendable () -> Bool)? {
        get { lock.withLock { _memoryProtectionRefuses } }
        set { lock.withLock { _memoryProtectionRefuses = newValue } }
    }

    /// The heartbeat's draining verdict: new Darkbloom work is refused, for a
    /// drain, for the owner, or for memory.
    var refusingDarkbloomWork: Bool {
        if lock.withLock({ _refusingNewWork || _ownerPausesPublic }) { return true }
        return memoryProtectionRefuses?() ?? false
    }

    /// The model of the pair slot a leader member serves (S09), nil when it
    /// serves none. A member's client hands the loop an inference request only
    /// while this is set; otherwise it answers the no-model refusal itself.
    public var memberPairSlotModel: String? {
        get { lock.withLock { _memberPairSlotModel } }
        set { lock.withLock { _memberPairSlotModel = newValue } }
    }

    /// Why the provider refuses work while connected (an add-on hold or the
    /// owner pause). Every heartbeat and registration copies it; the loop's
    /// `publishBusy()` writes it before the event heartbeat that announces a
    /// change.
    public var busy: ProviderBusy? {
        get { lock.withLock { _busy } }
        set { lock.withLock { _busy = newValue } }
    }

    /// Latest provider pressure/drain snapshot (`pressure_signals` feature).
    /// Nil with the feature off, so heartbeats and registration encode the
    /// exact parent wire shape.
    public var pressure: ProviderPressureSignal? {
        get { lock.withLock { _pressure } }
        set { lock.withLock { _pressure = newValue } }
    }

    /// Additive `pressure_protocol` capability advertised on register and
    /// heartbeat only while the feature is enabled.
    public var pressureProtocol: Int? {
        get { lock.withLock { _pressureProtocol } }
        set { lock.withLock { _pressureProtocol = newValue } }
    }

    public var pressureShedRefusals: UInt64 {
        get { lock.withLock { _pressureShedRefusals } }
        set { lock.withLock { _pressureShedRefusals = newValue } }
    }

    /// Atomic snapshot of the pressure fields a heartbeat or registration sends.
    func pressureHeartbeatFields() -> (protocolVersion: Int?, signal: ProviderPressureSignal?) {
        lock.withLock { (_pressureProtocol, _pressure) }
    }

    /// The resume ids of the resumable requests the loop holds or runs,
    /// newest first (`ProviderLoop+RequestResume.swift`). Every registration
    /// lists them, so a reconnect that registers before the loop has seen
    /// the disconnect still lists the requests it is about to hold.
    var resumableRequests: [String] {
        get { lock.withLock { _resumableRequests } }
        set { lock.withLock { _resumableRequests = newValue } }
    }

    /// Model admission mirrors are separate from whole-provider draining:
    /// probes refuse immediately without changing the heartbeat status.
    func setModelAdmissionDraining(_ modelID: String, _ draining: Bool) {
        lock.withLock {
            if draining {
                _modelAdmissionDrains.insert(modelID)
                // Also close periodic heartbeat routing before the actor's
                // full capacity rebuild can suspend on an engine snapshot.
                if var capacity = _backendCapacity {
                    for index in capacity.slots.indices where capacity.slots[index].model == modelID {
                        capacity.slots[index].state = "reloading"
                    }
                    _backendCapacity = capacity
                }
            } else {
                _modelAdmissionDrains.remove(modelID)
                // Keep a stale reloading snapshot conservative until the
                // actor rebuilds the actual live replacement/retained slot.
            }
        }
    }

    /// What a capacity quote for `modelID` refuses on.
    func refusingNewWork(forModel modelID: String) -> Bool {
        lock.withLock { _refusingNewWork || _ownerPausesPublic || _modelAdmissionDrains.contains(modelID) }
    }

    /// The capacity payload of the LAST heartbeat actually sent on the
    /// current connection, seq-stamped (routing v2). This is the lock-backed
    /// published snapshot the capacity-quote path reads: quotes must be
    /// computed from state the coordinator can order by `capacity_seq`, never
    /// from a rebuild it has not seen — and reading it here costs one unfair
    /// lock, no hop to the inference engine actor, no blocking of
    /// admission/decode.
    public var publishedCapacity: BackendCapacity? {
        lock.withLock { _publishedCapacity }
    }

    /// Stamp the given heartbeat capacity payload with the next per-connection
    /// `capacity_seq` (starting at 1) and publish it as the quote snapshot,
    /// atomically. Called for EVERY outbound heartbeat — 5s baseline and
    /// event-triggered alike — so seq is dense and strictly monotonic within a
    /// connection. A nil payload (capacity not yet rebuilt after startup) is
    /// passed through without burning a seq: `capacity_seq` only ever rides an
    /// actual `backend_capacity` object.
    public func stampAndPublishHeartbeatCapacity(
        _ capacity: BackendCapacity?
    ) -> BackendCapacity? {
        lock.withLock { stampHeartbeatCapacityLocked(capacity) }
    }

    private func stampHeartbeatCapacityLocked(_ candidate: BackendCapacity?) -> BackendCapacity? {
        guard var capacity = candidate else { return nil }
        // The caller may have read this payload before a model drain
        // began. Project the live fence under the publication lock so
        // that old snapshot cannot advertise the target as routable.
        for index in capacity.slots.indices
            where _modelAdmissionDrains.contains(capacity.slots[index].model)
        {
            capacity.slots[index].state = "reloading"
        }
        _capacitySeq &+= 1
        capacity.capacitySeq = _capacitySeq
        let agedProcessMemory = capacity.telemetry?.processMemory?
            .agedForHeartbeat(now: DispatchTime.now().uptimeNanoseconds)
        capacity.telemetry?.processMemory = agedProcessMemory
        _publishedCapacity = capacity
        return capacity
    }

    /// Reset the capacity-seq session on a fresh coordinator connection: the
    /// contract is per-connection monotonicity starting at 1, and the stale
    /// published snapshot must not answer quotes for a connection whose
    /// coordinator never saw it.
    public func resetCapacitySession() {
        lock.withLock {
            _capacitySeq = 0
            _publishedCapacity = nil
            _prefixCacheAdvertisementCoalescer.resetForNewConnection()
        }
    }

    /// nil when `DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE` is off: the caller
    /// sends the full advertisement exactly as before.
    func prefixCacheHeartbeatAdvertisement(
        at now: ContinuousClock.Instant = .now
    ) -> (
        snapshot: PrefixCacheAdvertisementCoalescer.Snapshot,
        decision: PrefixCacheAdvertisementCoalescer.Decision
    )? {
        guard lock.withLock({ _prefixCacheAdvertisementCoalescer.isEnabled }) else { return nil }
        let snapshot = PrefixCacheAdvertisementCoalescer.Snapshot(prefixCacheV2Advertisement())
        let decision = lock.withLock {
            _prefixCacheAdvertisementCoalescer.decision(for: snapshot, at: now)
        }
        return (snapshot, decision)
    }

    func recordPrefixCacheHeartbeatSent(
        _ snapshot: PrefixCacheAdvertisementCoalescer.Snapshot,
        at now: ContinuousClock.Instant
    ) {
        lock.withLock { _prefixCacheAdvertisementCoalescer.recordHeartbeatSent(snapshot, at: now) }
    }

    func recordPrefixCacheRegistrationSent(
        _ advertisement: (
            protocolVersion: Int,
            models: [PrefixCacheV2Capability],
            memoryModels: [PrefixCacheV2Capability],
            statuses: [PrefixCacheModelStatus],
            donationOutcomes: [PrefixCacheDonationOutcomeCount]
        ),
        at now: ContinuousClock.Instant = .now
    ) {
        guard lock.withLock({ _prefixCacheAdvertisementCoalescer.isEnabled }) else { return }
        let snapshot = PrefixCacheAdvertisementCoalescer.Snapshot(advertisement)
        lock.withLock { _prefixCacheAdvertisementCoalescer.noteRegistrationSent(snapshot, at: now) }
    }

    func setPrefixCacheSnapshot(
        sources: [String: any DurablePrefixCacheEvidenceSource],
        memorySources: [String: ResidentPrefixCacheEvidence] = [:],
        statuses: [PrefixCacheModelStatus],
        runtimeIdentityAvailable: Bool
    ) {
        lock.withLock {
            _prefixCacheV2Sources = sources
            _prefixCacheMemorySources = memorySources
            _prefixCacheStatuses = statuses
            _prefixCacheRuntimeIdentityAvailable = runtimeIdentityAvailable
        }
    }

    func prefixCacheV2Advertisement() -> (
        protocolVersion: Int,
        models: [PrefixCacheV2Capability],
        memoryModels: [PrefixCacheV2Capability],
        statuses: [PrefixCacheModelStatus],
        donationOutcomes: [PrefixCacheDonationOutcomeCount]
    ) {
        let snapshot = lock.withLock {
            (
                sources: _prefixCacheV2Sources,
                memorySources: _prefixCacheMemorySources,
                statuses: _prefixCacheStatuses,
                runtimeIdentityAvailable: _prefixCacheRuntimeIdentityAvailable
            )
        }
        let sources = snapshot.sources
        var models: [PrefixCacheV2Capability] = []
        var statuses = snapshot.statuses.map { status in
            let current: PrefixCacheModelStatus
            if let source = sources[status.modelId] {
                let advertisement = source.prefixCacheAdvertisement(base: status)
                if let capability = advertisement.capability {
                    models.append(capability)
                }
                current = advertisement.status
            } else {
                current = status
            }
            return snapshot.runtimeIdentityAvailable
                ? current : current.withoutRuntimeIdentity()
        }.sorted { $0.modelId < $1.modelId }
        if !snapshot.runtimeIdentityAvailable {
            models.removeAll(keepingCapacity: true)
        }
        let capableModels = Set(models.map(\.modelId))
        statuses = statuses.filter { status in
            status.state != .ready ||
                (status.isConcreteReady && capableModels.contains(status.modelId))
        }
        let readyModels = Set(
            statuses.lazy.filter(\.isConcreteReady).map(\.modelId))
        models.removeAll { !readyModels.contains($0.modelId) }
        models.sort { $0.modelId < $1.modelId }
        let memoryModels = snapshot.runtimeIdentityAvailable
            ? snapshot.memorySources.values.compactMap { $0.capability() }.sorted { $0.modelId < $1.modelId }
            : []
        return (
            (models.isEmpty && memoryModels.isEmpty) || !snapshot.runtimeIdentityAvailable ? 1 : 2,
            models,
            memoryModels,
            statuses,
            PrefixCacheDonationTelemetry.shared.snapshot()
        )
    }
}

// MARK: - os_unfair_lock wrapper (Sendable-safe)

internal final class OSAllocatedUnfairLock: @unchecked Sendable {
    private let _lock: UnsafeMutablePointer<os_unfair_lock>

    init() {
        _lock = .allocate(capacity: 1)
        _lock.initialize(to: os_unfair_lock())
    }

    deinit {
        _lock.deinitialize(count: 1)
        _lock.deallocate()
    }

    func withLock<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(_lock)
        defer { os_unfair_lock_unlock(_lock) }
        return body()
    }
}

/// `EndedEarlyCounts` behind the unfair lock, for `AtomicProviderStats`.
internal final class LockedEndedEarlyCounts: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var value = EndedEarlyCounts()

    func add(_ cause: InferenceEarlyEndCause) { lock.withLock { value.add(cause) } }
    var counts: EndedEarlyCounts { lock.withLock { value } }
}

// MARK: - LinkActivityTracker (time of the last inbound frame)

/// Records when the last frame came in from the coordinator: a pong, a ping or
/// a message. The pong handler and the receive callback update it on the
/// connection's queue; the ping task reads it on the cooperative thread pool.
/// Until the first frame it holds the session's start, the instant that the
/// session's `CoordinatorLinkWatch` starts from, so every recorded frame is
/// later than that start.
internal final class LinkActivityTracker: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var last: ContinuousClock.Instant

    init(start: ContinuousClock.Instant) {
        last = start
    }

    func recordInbound() {
        let now = ContinuousClock.now
        lock.withLock { last = now }
    }

    var lastInbound: ContinuousClock.Instant { lock.withLock { last } }
}

// MARK: - CoordinatorSessionRecorder (how one connection attempt ended)

/// Records how one connection attempt ends, for `CoordinatorReconnectPolicy`.
/// The actor marks the session open after it sends `register`; the receive
/// callback records the coordinator's close code on `connectionQueue`. The
/// actor reads the result after the attempt ends.
internal final class CoordinatorSessionRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var openedAt: ContinuousClock.Instant?
    private var closeCode: UInt16?
    private var closeReason: String?

    func markOpened() {
        let now = ContinuousClock.now
        lock.withLock { openedAt = now }
    }

    /// `receiveLoop` ends at the first close frame, so this runs at most once.
    func recordClose(code: UInt16, reason: String?) {
        lock.withLock {
            closeCode = code
            closeReason = reason
        }
    }

    func end() -> CoordinatorSessionEnd {
        let now = ContinuousClock.now
        return lock.withLock {
            CoordinatorSessionEnd(
                openDuration: openedAt.map { now - $0 }, closeCode: closeCode, closeReason: closeReason)
        }
    }
}

// MARK: - ShutdownFlag

/// Thread-safe shutdown state shared between the CoordinatorClient actor and
/// its connection child tasks. A lock-backed Bool is enough here and avoids a
/// per-frame actor hop in the outbound WebSocket writer.
internal final class ShutdownFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var requested = false

    var isRequested: Bool {
        lock.withLock { requested }
    }

    func request() {
        lock.withLock { requested = true }
    }
}

// MARK: - ManagedAtomic

private final class ManagedAtomic<Value: FixedWidthInteger>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func load() -> Value {
        lock.withLock { value }
    }

    func store(_ value: Value) {
        lock.withLock { self.value = value }
    }

    func add(_ delta: Value) {
        lock.withLock { value &+= delta }
    }
}
