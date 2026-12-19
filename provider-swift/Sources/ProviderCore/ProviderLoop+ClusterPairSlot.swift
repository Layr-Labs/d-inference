import Foundation
import DarkbloomClusterRemote
import MLXLMCommon

// The cluster pair as an ordinary provider slot (S09).
//
// A leader member serves its pair's one model through the same `ModelSlot`,
// EngineV2 bridge, inference handler, cancellation and heartbeat a solo
// provider uses. Nothing here loads weights or touches Metal: the two owner
// processes hold the model, and the slot holds only the bridge built by
// `DistributedEngineFactory.makeRegistryEntry` over their execution owner. The
// coordinator then sees one loaded slot and a provider that is not draining
// (C14), and routes `inference_request` to it like any other.
//
// Modelled on `ProviderLoop+NativeMiMo.swift` (an out-of-process owner behind
// a published slot), without its in-process native transaction: the owner's
// own readiness decides whether the slot exists. Losing either rank retires
// the slot at once; a retired slot is never republished. The member session
// that committed the start publishes a fresh one for its next start.

/// What a pair slot serves: the pair's one model, as the leader's installed
/// setup describes it. The caller loads the tokenizer from the model's
/// directory (metadata only) and keeps the owner it passes to `publish`.
public struct ClusterPairSlotSpecification: Sendable {
    public let publicModelID: String
    public let modelType: String?
    public let tokenizer: TokenizerHandle
    public let eosTokenIDs: Set<Int>
    public let expectedIdentity: DistributedResidentIdentity
    public let profile: DistributedResidentExecutionProfile
    public let firstTokenBudgetPolicy: DistributedFirstTokenBudgetPolicy?
    public let residentPrefixEvidence: ResidentPrefixCacheEvidence?
    /// The artifact's total weight bytes across both ranks. Diagnostics and
    /// sizing only: no byte of it is resident in this process.
    public let artifactBytes: Int
    /// Per-request pair telemetry for this slot (S24); nil records nothing.
    public let pairTelemetry: DistributedPairTelemetryContext?
    /// The model's directory on this Mac. With it the slot's stop set and
    /// sampling defaults are a single-Mac slot's (`DistributedEngineFactory`).
    public let modelDirectory: URL?

    public init(publicModelID: String, modelType: String?, tokenizer: TokenizerHandle, eosTokenIDs: Set<Int>,
                expectedIdentity: DistributedResidentIdentity, profile: DistributedResidentExecutionProfile,
                firstTokenBudgetPolicy: DistributedFirstTokenBudgetPolicy? = nil,
                residentPrefixEvidence: ResidentPrefixCacheEvidence? = nil, artifactBytes: Int = 0,
                modelDirectory: URL? = nil, pairTelemetry: DistributedPairTelemetryContext? = nil) {
        self.publicModelID = publicModelID; self.modelType = modelType; self.tokenizer = tokenizer
        self.eosTokenIDs = eosTokenIDs; self.expectedIdentity = expectedIdentity; self.profile = profile
        self.firstTokenBudgetPolicy = firstTokenBudgetPolicy; self.residentPrefixEvidence = residentPrefixEvidence
        self.artifactBytes = max(0, artifactBytes); self.modelDirectory = modelDirectory
        self.pairTelemetry = pairTelemetry
    }
}

// `ClusterPairSlotError` lives beside the serving seam (Coordinator/NativePairMemberServing.swift).

/// Identity of one published pair slot. `ProviderModelContainer.clusterPair`
/// carries it, so the slot has a container identity without a container.
final class ClusterPairSlotHandle: @unchecked Sendable {
    let id = UUID()
    let modelID: String
    /// The pair session's membership epoch (a committed start's epoch).
    let membershipEpoch: UUID
    let tokenizer: TokenizerHandle
    let sizing: SlotSizingSnapshot
    let owner: ClusterPairSlotOwner
    /// The profile's request lifetime, the unit of a queued local request's
    /// ceiling (`DistributedRequestQueue.Limits.waitCeiling`).
    let requestTimeout: Duration
    /// The prompt, output and context the pair's mode serves
    /// (`DistributedResidentExecutionProfile.served`): what its slot reports to
    /// the coordinator.
    let served: (promptTokens: Int, outputTokens: Int, contextTokens: Int)
    /// What it serves the owner's own requests (`DistributedResidentExecutionProfile.ownerServed`): what the leader
    /// lists on its local API.
    let ownerServed: (promptTokens: Int, outputTokens: Int, contextTokens: Int)
    let publishedAt = ContinuousClock.now

    init(modelID: String, membershipEpoch: UUID, tokenizer: TokenizerHandle, sizing: SlotSizingSnapshot,
         owner: ClusterPairSlotOwner, requestTimeout: Duration,
         served: (promptTokens: Int, outputTokens: Int, contextTokens: Int),
         ownerServed: (promptTokens: Int, outputTokens: Int, contextTokens: Int)? = nil) {
        self.modelID = modelID; self.membershipEpoch = membershipEpoch; self.tokenizer = tokenizer
        self.sizing = sizing; self.owner = owner; self.requestTimeout = requestTimeout; self.served = served
        self.ownerServed = ownerServed ?? served
    }

    /// The pair's batch lanes, which its engine admits at once.
    var lanes: Int { max(1, owner.concurrentRequests) }
}

/// The execution owner as the slot's engine sees it, with one addition: the
/// slot also hears every readiness loss. The engine installs the owner's one
/// invalidation observer, so this forwards everything else unchanged and
/// fans that one notification out to both.
final class ClusterPairSlotOwner: DistributedDeadlineExecutionOwner, @unchecked Sendable {
    private let inner: any DistributedResidentExecutionOwner
    private let lock = NSLock()
    private var engineHandler: (@Sendable () -> Void)?
    private var slotHandler: (@Sendable () -> Void)?
    private var invalidated = false

    init(_ inner: any DistributedResidentExecutionOwner) {
        self.inner = inner
        inner.setReadinessInvalidationHandler { [weak self] in self?.invalidate() }
    }

    var hasLostReadiness: Bool { lock.withLock { invalidated } }

    private func invalidate() {
        let handlers = lock.withLock { () -> [(@Sendable () -> Void)?] in
            invalidated = true
            return [engineHandler, slotHandler]
        }
        for handler in handlers { handler?() }
    }

    /// The slot's own observer. Installed after a loss, it runs at once.
    func setSlotInvalidationHandler(_ handler: @escaping @Sendable () -> Void) {
        let lost = lock.withLock { slotHandler = handler; return invalidated }
        if lost { handler() }
    }

    func readiness() -> DistributedResidentReadiness? {
        hasLostReadiness ? nil : inner.readiness()
    }
    /// The pair's batch lanes: the slot's engine admits as many requests at
    /// once as the pair it wraps serves (the protocol default would be one).
    var concurrentRequests: Int { inner.concurrentRequests }
    func setReadinessInvalidationHandler(_ handler: @escaping @Sendable () -> Void) {
        let lost = lock.withLock { engineHandler = handler; return invalidated }
        if lost { handler() }
    }
    func projectFirstToken(_ request: CBv2Request, admission: CBv2FirstTokenDeadlineAdmission) -> CBv2FirstTokenProjectedWork {
        inner.projectFirstToken(request, admission: admission)
    }
    func reserve(_ request: CBv2Request, identity: DistributedResidentIdentity,
                 profileID: String, capacityLimit: Int) throws -> any DistributedResidentRequestLease {
        guard !hasLostReadiness else { throw DistributedEngineError.unavailable }
        return try inner.reserve(request, identity: identity, profileID: profileID, capacityLimit: capacityLimit)
    }
    func reserve(_ request: CBv2Request, identity: DistributedResidentIdentity, profileID: String,
                 capacityLimit: Int, deadlineContext: DistributedRequestDeadlineContext) throws -> any DistributedResidentRequestLease {
        guard !hasLostReadiness else { throw DistributedEngineError.unavailable }
        if let deadlineOwner = inner as? any DistributedDeadlineExecutionOwner {
            return try deadlineOwner.reserve(request, identity: identity, profileID: profileID,
                capacityLimit: capacityLimit, deadlineContext: deadlineContext)
        }
        return try inner.reserve(request, identity: identity, profileID: profileID, capacityLimit: capacityLimit)
    }
    func shutdown() async { await inner.shutdown() }
}

extension ProviderLoop {
    /// The model of the pair slot this member serves, if one is published.
    var clusterPairSlotModelID: String? { clusterPairSlot?.modelID }

    /// Whether this member serves `modelID` through a live pair slot now.
    func clusterPairSlotServes(_ modelID: String) -> Bool {
        guard let handle = clusterPairSlot, handle.modelID == modelID,
              case .clusterPair(let published)? = modelSlots[modelID]?.modelContainer, published === handle else { return false }
        return !modelsUnloading.contains(modelID) && !handle.owner.hasLostReadiness
    }

    /// A member admits coordinator work only while it serves a pair slot and
    /// nothing else (drain, stop, a retirement reconnect) refuses it. The
    /// heartbeat reads this: one loaded slot and not draining, or draining
    /// with no slot.
    func refreshClusterMemberAdmission() {
        guard isClusterMember else { return }
        let serving = clusterPairSlot.map { clusterPairSlotServes($0.modelID) } ?? false
        state.refusingNewWork = !serving || isDraining || isShuttingDown || isReconnectingAfterRetirement
        // The client forwards requests while a slot exists, even a retiring
        // one, so each is answered by the loop with its own terminal.
        state.memberPairSlotModel = clusterPairSlot?.modelID
    }

    /// Publish the pair's slot. `owner` must already be ready (both ranks
    /// loaded). On success the slot's engine owns `owner` and retirement
    /// shuts it down; on a throw the caller still owns it and must shut it
    /// down, exactly as `DistributedEngineFactory` documents.
    @discardableResult
    public func publishClusterPairSlot(_ specification: ClusterPairSlotSpecification,
                                       owner inner: any DistributedResidentExecutionOwner) async throws -> UUID {
        try requireClusterPairPublication(specification.publicModelID)
        guard let ready = inner.readiness(), ready.identity == specification.expectedIdentity,
              ready.profileID == specification.profile.id, ready.requestCapacityBytes > 0 else {
            throw ClusterPairSlotError.ownerUnavailable
        }
        // The coordinator routes media by what this member registered: a pair
        // registered for images and video is served only while both ranks
        // serve them, so no media request reaches ranks that cannot.
        do {
            try ClusterMemberPreparation.requireRegisteredMedia(
                loopConfig.models.first { $0.id == specification.publicModelID }, ready: ready)
        } catch {
            logger.warning("Cluster pair slot not published: \(error)")
            throw ClusterPairSlotError.ownerUnavailable
        }
        let owner = ClusterPairSlotOwner(inner)
        let entry: MultiModelBatchSchedulerEngine.ModelRegistryEntry
        do {
            entry = try DistributedEngineFactory.makeRegistryEntry(
                owner: owner, expectedIdentity: specification.expectedIdentity,
                publicModelID: specification.publicModelID, profile: specification.profile,
                tokenizer: specification.tokenizer, eosTokenIDs: specification.eosTokenIDs,
                modelType: specification.modelType, firstTokenBudgetPolicy: specification.firstTokenBudgetPolicy,
                residentPrefixEvidence: specification.residentPrefixEvidence,
                modelDirectory: specification.modelDirectory, pairTelemetry: specification.pairTelemetry)
        } catch { throw ClusterPairSlotError.ownerUnavailable }
        guard let bridge = entry.engineV2Bridge else { throw ClusterPairSlotError.ownerUnavailable }
        // The pair's MTP posture (`darkbloom status`, the slot posture telemetry): ranks whose readiness names the
        // resident assistant they loaded (`ClusterQwenTensorAssistantReady`) decode with it; any other pair keeps the
        // disabled posture.
        if ready.tensorAssistant != nil {
            await bridge.configureMTPStatus(.init(configured: true, active: true, reason: nil, source: nil, revision: nil,
                                                  artifactBytes: 0, assistantBytes: 0))
        }
        let profile = specification.profile
        let sizing = SlotSizingSnapshot(weightsBytes: specification.artifactBytes, fp16KVBytesPerToken: 0,
            maxContextLength: profile.maxContextTokens,
            defaultMaxTokens: min(profile.maxOutputTokens, Self.schedulerDefaultMaxTokens))
        let handle = ClusterPairSlotHandle(modelID: specification.publicModelID,
            membershipEpoch: specification.expectedIdentity.membershipEpoch,
            tokenizer: specification.tokenizer, sizing: sizing, owner: owner, requestTimeout: profile.requestTimeout,
            served: profile.served, ownerServed: profile.ownerServed)
        // No suspension since the checks above: publication is atomic on
        // this actor with them.
        try requireClusterPairPublication(specification.publicModelID)
        modelSlots[specification.publicModelID] = ModelSlot(
            engineBundle: ProviderEngineBundle(targetOnly: bridge), modelContainer: .clusterPair(handle),
            tokenizer: specification.tokenizer, sizing: sizing,
            modelArtifactSHA256: specification.expectedIdentity.artifactSHA256, cacheEligibleWeightHash: nil,
            isVLM: false, modelType: specification.modelType, lastInferenceAt: .now)
        clusterPairSlot = handle
        let id = handle.id
        owner.setSlotInvalidationHandler { [weak self] in
            Task { await self?.retireClusterPairSlot(id, reason: Self.readinessLostReason) }
        }
        await engineV2Runtime.register(modelId: specification.publicModelID, bridge: bridge)
        // A loss or stop during the registration hop retires this slot; do
        // not reopen admission over it, even while its retirement runs.
        guard clusterPairSlotIsLive(handle) else { return id }
        // Warmup canary (S18): one throwaway generation before admission
        // opens; a pair that cannot generate is retired, not served.
        if let timeout = clusterPairWarmupTimeoutSeconds {
            let warmup = await Self.runClusterPairWarmup(bridge: bridge, modelID: specification.publicModelID,
                                                         timeoutSeconds: timeout)
            clusterPairWarmup = warmup
            logger.info("Cluster pair warmup canary \(warmup.description)")
            guard clusterPairSlotIsLive(handle) else { return id }
            guard warmup.succeeded else {
                await retireClusterPairSlot(id, reason: "warmup canary failed: \(warmup.detail ?? "no detail")")
                return id
            }
        }
        // Admission opens, the coordinator's and the local API's alike: its
        // gate refused every request made during the canary (one already
        // queued for a lane has waited for this).
        clusterPairAdmissionOpenSlotID = handle.id
        refreshClusterMemberAdmission()
        wakeClusterPairLocalWaiters()
        syncWarmModelState()
        startClusterPairCapacityRefresh()
        await refreshClusterPairCapacity()
        logger.info("Cluster pair slot published (\(handle.id.uuidString.prefix(8)))")
        // Both ranks loaded and, with the canary on, the pair answered its first request: it serves now.
        Self.reportPair(ClusterOnboardingPairReport.servingLine(warmupSeconds: clusterPairWarmup.flatMap { $0.succeeded ? $0.seconds : nil }))
        if let client = coordinatorClient { await client.sendEventHeartbeat() }
        return id
    }

    static let readinessLostReason = "pair readiness lost"

    /// Whether `handle` is still the published slot and no retirement of it
    /// has begun. A retirement can start during any publication hop.
    private func clusterPairSlotIsLive(_ handle: ClusterPairSlotHandle) -> Bool {
        clusterPairSlot === handle && !modelsUnloading.contains(handle.modelID)
    }

    private func requireClusterPairPublication(_ modelID: String) throws {
        guard isClusterMember else { throw ClusterPairSlotError.notServing("solo provider") }
        guard !isShuttingDown, !isDraining, !memberControlRequiresStop else {
            throw ClusterPairSlotError.notServing("member stopping")
        }
        guard clusterPairSlot == nil, modelSlots.isEmpty, !modelsUnloading.contains(modelID) else {
            throw ClusterPairSlotError.notServing("a pair slot is already published or retiring")
        }
        guard loopConfig.models.contains(where: { $0.id == modelID }) else { throw ClusterPairSlotError.unknownModel }
    }

    /// Retire the pair slot: close admission, drain the request in flight,
    /// then shut the bridge, whose engine shuts down the owner. Idempotent; a
    /// call for an older slot id does nothing. Returns whether this call
    /// retired a slot.
    @discardableResult
    func retireClusterPairSlot(_ id: UUID? = nil, reason: String) async -> Bool {
        guard let handle = clusterPairSlot, id == nil || handle.id == id else { return false }
        let modelID = handle.modelID
        guard !modelsUnloading.contains(modelID) else {
            try? await waitForModelUnload(modelID)
            return false
        }
        modelsUnloading.insert(modelID)
        // Local admission closes with the slot: its waiters hear 503 now; its
        // local requests in flight drain below with the Darkbloom ones.
        clusterPairAdmissionOpenSlotID = nil
        wakeClusterPairLocalWaiters()
        logger.info("Cluster pair slot retiring (\(handle.id.uuidString.prefix(8))): \(reason)")
        // Fixed words only: a warm-up failure's detail is the engine's own text.
        Self.reportPair(ClusterOnboardingPairReport.stoppedLine(reason.hasPrefix("warmup canary failed") ? "its first request failed" : reason))
        if reason == Self.readinessLostReason {
            // S24: serving ended without being asked to. A planned stop
            // retires the slot first with its own reason and records nothing.
            ClusterObservability.current().record(.init(severity: .error, source: "leader", stateCode: .sessionFailed,
                reason: .peerLost, message: "The pair's readiness was lost while its slot was published (a rank ended or its lease lapsed)",
                jobID: handle.membershipEpoch.uuidString.lowercased(), modelID: modelID))
        }
        clusterPairCapacityTask?.cancel()
        clusterPairCapacityTask = nil
        refreshClusterMemberAdmission()
        syncWarmModelState()
        if let client = coordinatorClient { await client.sendEventHeartbeat() }
        let bridge = modelSlots[modelID]?.engineV2
        await engineV2Runtime.unregister(modelId: modelID)
        // Graceful: a running request finishes unless the pair already lost a
        // rank, in which case the engine has failed it. The engine then shuts
        // the owner down, which ends both ranks' work and lets each owner
        // release its device.
        await bridge?.shutdown()
        if case .clusterPair(let published)? = modelSlots[modelID]?.modelContainer, published === handle {
            modelSlots.removeValue(forKey: modelID)
        }
        if clusterPairSlot === handle { clusterPairSlot = nil }
        modelsUnloading.remove(modelID)
        for waiter in unloadingWaiters.removeValue(forKey: modelID) ?? [] { waiter.resume() }
        refreshClusterMemberAdmission()
        syncWarmModelState()
        await refreshClusterPairCapacity()
        if let client = coordinatorClient { await client.sendEventHeartbeat() }
        logger.info("Cluster pair slot retired (\(handle.id.uuidString.prefix(8)))")
        return true
    }

    /// A stopping member ends its pair session while its control connection
    /// is still open, and only then retires what is left of its pair slot.
    /// Every stop comes here, the update restart too: the supervisor's SIGTERM
    /// reaches the cluster service, which stops this part with SIGTERM, and the
    /// part's cancellation runs `drainAndShutdown` or `shutdownStoppedClusterMember`.
    ///
    /// The session ends first, the way a coordinator's cancel ends it: its
    /// cancel retires the slot it serves (`stopServingCommittedStart`), fences
    /// its owner through the owner's own endpoint, and sends the authenticated
    /// release receipt once the owner released its device. The stop waits for
    /// that, bounded, before the connection closes. Do not retire the slot
    /// first: the leader's pair engine then shuts the owner down outside the
    /// session (`ClusterWorkerPair.shutdown`). An owner ended that way can lack
    /// the release proof a receipt needs, so the session sends
    /// `native_pair_cancel` and no receipt, and the coordinator holds both
    /// devices until the last grant plus 40 s. Closing the connection before
    /// the receipt has the same cost.
    func releaseClusterMemberSessionBeforeClose() async {
        guard isClusterMember else { return }
        if let control = nativePairMemberControl,
           !(await control.endSessionBeforeClose(timeout: memberSessionReleaseTimeout)) {
            logger.warning("Cluster member stopping: the pair session did not release within \(Int(memberSessionReleaseTimeout)) s; closing the control connection anyway")
        }
        // A slot whose session already ended, or a member without a session.
        await retireClusterPairSlot(reason: "member stopping")
    }
    /// The bound on a stopping member's wait for its release receipt. An owner
    /// releases within about 0.6 s of a cancel on hardware (DevNet,
    /// 2026-11-18). The coordinator holds the pair's devices until the last
    /// granted expiry plus 40 s, which is at least 40 s after a stop while
    /// the session runs, so a receipt sent within this bound still reaches a
    /// coordinator that holds them. The cluster service gives a stopping part 300 s
    /// (`ClusterServiceAgentPlan.partStopGraceSeconds`), so this wait never
    /// makes the service give up on the part, and an update cannot hang on it.
    static let memberSessionReleaseTimeoutSeconds: TimeInterval = 30

    /// The member's capacity: the pair slot's bridge, or no slot. Never a
    /// local memory sample: the pair's memory is on its owners, and a member
    /// refuses solo loads, so it offers no load headroom.
    func refreshClusterPairCapacity() async {
        guard isClusterMember, !isShuttingDown else { return }
        capacitySnapshotTicket &+= 1
        let ticket = capacitySnapshotTicket
        let summary = await engineV2Runtime.capacitySummary(fleetKV: nil)
        guard ownsCapacitySnapshot(ticket) else { return }
        let slots = summary.slots.filter { slot in clusterPairSlot.map { slot.model == $0.modelID } ?? false }
        state.backendCapacity = BackendCapacity(slots: slots, gpuMemoryActiveGb: 0,
            gpuMemoryPeakGb: 0, gpuMemoryCacheGb: 0,
            totalMemoryGb: Double(loopConfig.hardware.memoryGb), freeForLoadGb: 0)
        let pairModelID = publishPairCache ? clusterPairSlot?.modelID : nil
        let prefixSlots = modelSlots.compactMap { modelId, slot -> (String, EngineV2Bridge)? in
            guard modelId == pairModelID else { return nil }
            return (modelId, slot.engineV2)
        }
        publishPrefixCacheSnapshot(prefixSlots)
        state.inferenceActive = summary.activeRequests > 0
        scheduleEventHeartbeatIfMaterial()
        writeDaemonState()
        // Each Darkbloom request's end comes through here (`updateAggregateCapacity`),
        // as does the periodic refresh: a lane may be free for a local waiter.
        wakeClusterPairLocalWaiters()
    }

    /// A member runs no solo capacity monitor; while a pair slot is
    /// published this keeps its slot state (idle / running) current.
    private func startClusterPairCapacityRefresh() {
        clusterPairCapacityTask?.cancel()
        let interval = UInt64(max(1, loopConfig.config.coordinator.heartbeatIntervalSecs / 2)) * 1_000_000_000
        clusterPairCapacityTask = Task { [weak self] in
            while !Task.isCancelled {
                // The nanoseconds overload; see startCapacityRefreshMonitor.
                try? await Task.sleep(nanoseconds: interval)
                if Task.isCancelled { break }
                await self?.refreshClusterPairCapacity()
            }
        }
    }
}
