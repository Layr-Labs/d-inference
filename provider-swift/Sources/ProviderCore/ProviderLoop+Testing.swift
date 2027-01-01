/// ProviderLoop -- test-only seams.
///
/// Internal accessors used exclusively by ProviderCoreTests (via
/// `@testable import`) to drive otherwise-private flows without the real
/// coordinator event loop or download path. Not used by production code.

import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import MLXLMServer
import MLXVLM
#if canImport(os)
import os
#endif

extension ProviderLoop {
    /// Test seam: number of advertised models (startup ∪ prefetched).
    func advertisedModelCount() -> Int { advertisedModels.count }

    /// Test seam: whether a model id is currently advertised.
    func isModelAdvertised(_ id: String) -> Bool { advertisedModels[id] != nil }

    #if DEBUG
    /// Test seam: the output a resumable request keeps (request resume v1).
    func setRequestResumeMaxBufferedBytesForTesting(_ bytes: Int) { requestResumeMaxBufferedBytes = bytes }
    #endif

    #if DEBUG
    /// Test seam: advertise a model the supported-set filter would drop, to
    /// exercise `ensureModelLoaded`'s own refusals behind that filter.
    func advertiseBypassingSupportedSetForTesting(_ model: ModelInfo) {
        advertisedModels[model.id] = model
    }
    #endif

    func advertisedModelWeightHashForTesting(_ id: String) -> String? {
        advertisedModels[id]?.weightHash
    }

    func loadedModelHashesSnapshotForTesting() -> [String: String] {
        loadedModelHashesSnapshot()
    }

    /// Test seam: recorded weight hash for a model (nil when unknown).
    func modelHashForTesting(_ id: String) -> String? { modelHashes[id] }

    func liveModelHashForTesting(_ id: String) -> String? { liveModelHashes[id] }

    /// Test seam: exposes the prefetch pre-check decision.
    func prefetchPreCheckForTesting(_ id: String) -> PrefetchPreCheck { prefetchPreCheck(modelId: id) }

    /// Test seam: drive the declarative `desired_models` reconcile directly (the
    /// real entry point, `reconcileDesiredModels`, is private and otherwise only
    /// reached via the coordinator event loop). Lets a unit test prove that a
    /// desired build the provider lacks triggers a prefetch, and that the
    /// previous build is recorded for the hard-swap drop.
    func reconcileDesiredModelsForTesting(_ entries: [CoordinatorMessage.DesiredModelEntry], send: SendHandle) async {
        await reconcileDesiredModels(entries, send: send)
    }

    /// Test seam: the current effective concurrent-slot cap (tracks the live
    /// advertised set, clamped to `[1, backend.maxModelSlots]`).
    func maxModelSlotsForTesting() -> Int { maxModelSlots }

    /// Test seam: override the desired-build prefetch retry backoff schedule
    /// (the production default waits tens of seconds between attempts).
    func setDesiredPrefetchRetryDelaysForTesting(_ delays: [Duration]) {
        desiredPrefetchRetryDelays = delays
    }

    /// Test seam: shorten shutdown's wait for an unload that never finishes
    /// (production waits `defaultShutdownUnloadWait` per slot).
    func setShutdownUnloadWaitForTesting(_ wait: Duration) {
        shutdownUnloadWait = wait
    }

    /// Test seam: number of scheduled (not yet fired) desired-prefetch retries.
    func pendingDesiredPrefetchRetriesForTesting() -> Int { desiredPrefetchRetryTasks.count }

    /// Desired builds deferred for a capacity reason (reserve-raise preflight
    /// refusal or a load in flight), awaiting a capacity-change re-offer.
    func reserveDeferredPrefetchesForTesting() -> Set<String> { reserveDeferredPrefetches }

    /// Test seam: install a fake prefetcher and (re)build the prefetch
    /// coordinator against a given coordinator client. Used by unit tests to
    /// exercise the handler without the real download path.
    func installPrefetchCoordinatorForTesting(
        _ coordinator: ModelPrefetchCoordinator,
        client: CoordinatorClient,
        send: SendHandle? = nil
    ) {
        self.coordinatorClient = client
        self.prefetchCoordinator = coordinator
        if let send { self.outboundSend = send }
    }

    // MARK: - Startup preload seams

    /// Test seam: redirect the loaded-models persistence file to a temp path
    /// so persistence tests never touch the operator's real
    /// `~/.darkbloom/loaded-models.json`, and arm the persistence gate
    /// (production arms it in `run()`).
    func setLoadedModelsFileForTesting(_ url: URL?) {
        loadedModelsFileOverride = url
        loadedModelsPersistenceEnabled = url != nil
    }

    /// Test seam: the startup security posture `run()` acts on. Release builds
    /// collect it in `applySecurityHardening`; DEBUG builds leave it unset.
    func setSecurityPostureForTesting(_ posture: SecurityPosture?) {
        securityPosture = posture
    }

    #if DEBUG
    /// Test seam: the request-signing keys blind requests are verified
    /// against, in place of the build's (`BlindRequestRegistration.pinnedKeys`).
    func setBlindRequestPinsForTesting(_ pins: [CoordinatorRequestSigningPin]) {
        blindRequestPins = pins
    }

    /// Test seam: every later request's usage seal fails, as a failed seal would.
    func setUsageSealFailsForTesting(_ fails: Bool) {
        usageSealFailsForTesting = fails
    }

    /// Test seam: the local usage history goes to `url`, not the user's.
    func setUsageHistoryForTesting(_ url: URL) {
        usageHistory = ProviderUsageHistory(url: url)
    }

    /// Test seam: every later blind request's usage signature fails, as a
    /// failed signer would.
    func setBlindUsageSigningFailsForTesting(_ fails: Bool) {
        blindUsageSigningFailsForTesting = fails
    }

    /// Test seam: startup collects its posture with the real collector, on these
    /// boot-settings command results and kernel SIP value (`applySecurityHardening`).
    func setBootSettingsReadingForTesting(commands: SecurityCommandRunner, kernelSIP: SIPConfiguration?) {
        bootSettingsReadingOverride = (commands, kernelSIP)
    }
    #endif

    /// Test seam: startup's schedule for reading Secure Boot again after a failed read.
    func setSecureBootReadRetryForTesting(_ retry: SecureBootReadRetry) {
        secureBootReadRetry = retry
    }

    /// Test seam: what stopping the App Attest worker waits for and reports (`stopAppAttestWorkerAndWait`), where
    /// a test runs no worker: a retirement that hasn't finished, or one that failed.
    func setAppAttestWorkerRetirementForTesting(_ retirement: Task<Bool, Never>?) {
        appAttestWorkerRetirement = retirement
    }

    #if DEBUG
    /// Test seam: what serving's teardown and the end of a refusal's hold hear about native owners
    /// (`nativeOwnersRetired`), in order; the last answer repeats.
    func setNativeOwnersRetiredForTesting(_ answers: [Bool]) {
        let script = NativeOwnersRetiredScript(answers)
        nativeOwnersRetiredForTesting = { script.next() }
    }
    #endif

    /// Test seam: ends the stamp refresh a refusal before connecting started, on a loop that never ran (`run()`
    /// ends it otherwise).
    func endRefusalLivenessForTesting() {
        refusalLiveness?.cancel()
        refusalLiveness = nil
    }

    /// Test seam: redirect `writeDaemonState()` to a temp path. Per-loop and
    /// race-free, unlike a `DARKBLOOM_STATE_FILE` setenv, which is process
    /// global and can route a concurrently running suite's daemon-state
    /// write into this test's file (suites run in parallel).
    func setDaemonStateFileForTesting(_ url: URL?) {
        daemonStateFileOverride = url
    }

    /// Test seam: run `run()` against a mock coordinator without the OOM
    /// marker, the shared SSD cache root, or the APNs bridge.
    func setServeUsesHostServicesForTesting(_ enabled: Bool) {
        serveUsesHostServices = enabled
    }

    /// Test seam: isolate the APNs bridge and relay-availability flag per loop.
    func setAPNsBridgeForTesting(_ bridge: APNsBridge, relayAvailable: Bool) {
        apnsBridge = bridge
        serveHasAPNsRelay = relayAvailable
    }

    func hasLateAPNsTokenWatcherForTesting() -> Bool {
        apnsLateTokenTask != nil
    }

    /// Test seam: a shorter wait for a stopping member's release receipt.
    func setMemberSessionReleaseTimeoutForTesting(_ seconds: TimeInterval) {
        memberSessionReleaseTimeout = seconds
    }

    /// Test seam: seed the binary hash `run()` would cache for attestation.
    func setBinaryHashForTesting(_ hash: String?) {
        binaryHash = hash
    }

    func setPairCacheAdvertisementForTesting(_ enabled: Bool) {
        publishPairCache = enabled
    }

    /// Test seam: a shorter member negotiation window, set before `run()`.
    /// Every window rule stays the same; only its length changes.
    func setClusterMemberNegotiationWindowForTesting(_ window: Duration) {
        clusterMemberNegotiationWindow = window
    }

    /// Test seam: toggle the persistence gate independently of the path
    /// override (pins the "inert unless serving" guard).
    func setLoadedModelsPersistenceEnabledForTesting(_ enabled: Bool) {
        loadedModelsPersistenceEnabled = enabled
    }

    /// Test seam: record verified managed-load hashes to a temp file.
    func setVerifiedWeightHashesFileForTesting(_ url: URL?) {
        verifiedWeightHashesFile = url
    }

    /// Test seam: observe or replace the full weight read of a serving load.
    func setLoadWeightReaderForTesting(
        _ reader: @escaping @Sendable (URL, String) -> VerifiedWeightFiles?
    ) {
        loadWeightReader = reader
    }

    /// Test seam: the startup reads, as with their switches on.
    func setStartupReadingForTesting(_ reading: StartupWeightReading) { startupReading = reading }

    /// Whether `modelId`'s verified weight files are registered.
    func hasVerifiedWeightFilesForTesting(_ modelId: String) -> Bool {
        verifiedWeightFiles[modelId] != nil
    }

    /// Test seam: the `DARKBLOOM_TTFT_COLD_LOAD_RELEASE` choice, read at init.
    func setColdLoadReleasesWorkFIFOForTesting(_ enabled: Bool) {
        coldLoadReleasesWorkFIFO = enabled
    }

    func releasedAdmissionCountForTesting() -> Int { releasedAdmissions.count }

    func setCoordinatorQueueBudgetForTesting(requests: Int, bytes: Int) {
        coordinatorQueueBudget = CoordinatorQueueBudget(requests: requests, bytes: bytes)
    }

    func queuedCoordinatorBytesForTesting() -> Int { queuedCoordinatorBytes }

    /// Test seam: replace `ensureModelLoaded` in the startup preload driver
    /// with a scripted loader (no weights, no disk).
    func setStartupPreloadLoadOverrideForTesting(
        _ load: (@Sendable (String) async throws -> Void)?
    ) {
        startupPreloadLoadOverride = load
    }

    /// Test seam: replace the startup self-test decode with a scripted stub.
    func setStartupSelfTestOverrideForTesting(
        _ selfTest: (@Sendable (String) async throws -> Duration)?
    ) {
        startupSelfTestOverride = selfTest
    }

    /// Test seam: replace the preload admission's free-memory probe with a
    /// scripted value (the real probe reads live machine memory).
    func setStartupPreloadFreeMemoryOverrideForTesting(
        _ freeMemoryGb: (@Sendable () async -> Double)?
    ) {
        startupPreloadFreeMemoryOverride = freeMemoryGb
    }

    /// Test seam: the ordered startup preload plan (config list vs persisted
    /// set, dedup, advertised filter, slot cap).
    func startupPreloadPlanForTesting() -> [StartupPreloader.Candidate] {
        startupPreloadPlan()
    }

    /// Test seam: run the registration readiness gate (the production entry
    /// point is `run()`, which needs a live coordinator).
    func runStartupPreloadGateForTesting() async -> StartupPreloadGateOutcome {
        await runStartupPreloadGate()
    }

    /// Test seam: write the current loaded-model set to the persistence file
    /// (production write points are `ensureModelLoaded` / `unloadModel`).
    func persistLoadedModelSetForTesting() {
        persistLoadedModelSet()
    }

    /// Test seam: mark the loop as shutting down, so tests can assert the
    /// shutdown-teardown guard (unloads during shutdown must NOT rewrite the
    /// persisted serving set).
    func beginShutdownForTesting() {
        isShuttingDown = true
    }

    /// Test seam: whether the startup preload driver is still running.
    func startupPreloadTaskRunningForTesting() -> Bool {
        startupPreloadTask != nil
    }

    /// Test seam: install a live coordinator client (without the prefetch
    /// machinery `installPrefetchCoordinatorForTesting` requires) so the
    /// post-registration fail-closed retirement path can be exercised
    /// against a real client + mock coordinator.
    func setCoordinatorClientForTesting(_ client: CoordinatorClient) {
        coordinatorClient = client
    }

    // MARK: - ContinuousBatchingV2 seams

    /// Test seam: swap the process-global v2 runtime for an isolated
    /// instance so registration/consult assertions can't race other tests.
    func setEngineV2RuntimeForTesting(_ runtime: EngineV2Runtime) {
        engineV2Runtime = runtime
    }

    /// Test seam: install slot-factory hooks (EOS snapshot + engine builder
    /// + physical-memory override) so the re-slice + bridge construction
    /// path runs end-to-end with a scripted `CBv2Engine` — no model
    /// weights, no container reads.
    func setEngineV2SlotHooksForTesting(_ hooks: EngineV2SlotHooks?) {
        engineV2SlotHooks = hooks
    }

    /// Test seam: replace the rollback model-load call so the hot-swap
    /// selection transaction can verify restoration order and eviction-disabled
    /// identity without real weights.
    func setHotSwapRestoreForTesting(_ handler: (@Sendable (String, Bool) async throws -> Void)?) {
        hotSwapRestoreForTesting = handler
    }

    /// Test seam: drive the re-slice + slot-build orchestration directly
    /// (production entry point is `ensureModelLoaded`, which needs real
    /// weights). Computes fair-share grants against the CURRENT installed
    /// slots, shrinks them, builds the newcomer via the hooks' engine
    /// builder, and restores grants on throw — exactly the production path.
    func resliceAndBuildEngineV2SlotForTesting(
        modelId: String,
        modelType: String?,
        isVLM: Bool = false,
        modelDirectory: URL? = nil,
        container: MLXLMCommon.ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot
    ) async throws -> EngineV2Bridge {
        // Convenience shape: box the container the way ensureModelLoaded
        // does (the test also holds its own reference, so unwind-ordering
        // assertions need the box variant below instead).
        try await resliceAndBuildEngineV2Slot(
            modelId: modelId,
            modelType: modelType,
            isVLM: isVLM,
            modelDirectory: modelDirectory,
            newcomer: EngineV2NewcomerBox(container),
            tokenizer: tokenizer,
            sizing: sizing
        )
    }

    /// MTP-aware variant of the production re-slice seam. The returned sizing
    /// and bundle expose whether an optional assistant survived admission.
    func resliceAndBuildEngineV2BundleForTesting(
        modelId: String,
        modelType: String?,
        newcomer: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        specDecPreparation: SpecDecPreparation
    ) async throws -> EngineV2SlotBuild {
        try await resliceAndBuildEngineV2Bundle(
            modelId: modelId,
            modelType: modelType,
            isVLM: false,
            modelDirectory: nil,
            newcomer: newcomer,
            tokenizer: tokenizer,
            targetSizing: sizing,
            specDecPreparation: specDecPreparation)
    }

    /// Box variant: the caller hands over container OWNERSHIP, so the
    /// unwind-ordering regression tests can observe (via a weak reference)
    /// that a failed build releases the newcomer's weights BEFORE survivor
    /// grants are restored.
    func resliceAndBuildEngineV2SlotForTesting(
        modelId: String,
        modelType: String?,
        isVLM: Bool = false,
        modelDirectory: URL? = nil,
        newcomer: EngineV2NewcomerBox,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot
    ) async throws -> EngineV2Bridge {
        try await resliceAndBuildEngineV2Slot(
            modelId: modelId,
            modelType: modelType,
            isVLM: isVLM,
            modelDirectory: modelDirectory,
            newcomer: newcomer,
            tokenizer: tokenizer,
            sizing: sizing
        )
    }

    /// Test seam: the post-bridge-guard failure unwind (retire bridge →
    /// release newcomer weights → regrow survivors, in that order).
    func unwindBuiltSlotAndRegrowForTesting(
        modelId: String,
        bridge: EngineV2Bridge,
        newcomer: EngineV2NewcomerBox
    ) async throws {
        try await unwindBuiltSlotAndRegrow(modelId: modelId, bridge: bridge, newcomer: newcomer)
    }

    /// Test seam: the unload-side re-slice (grow survivors back to their
    /// fair shares). Gated exactly like the production idle-unload path.
    func resliceGrowSurvivorsForTesting() async {
        await resliceGrowSurvivors()
    }

    /// Test seam: set a slot's last use, the load-time eviction's LRU signal.
    func setLastInferenceAtForTesting(modelId: String, _ instant: ContinuousClock.Instant) {
        modelSlots[modelId]?.lastInferenceAt = instant
    }

    /// Test seam: whether a model still has a resident slot.
    func hasModelSlotForTesting(_ modelId: String) -> Bool {
        modelSlots[modelId] != nil
    }

    // `awaitRegrowUnloadsForTesting` and `holdRegrowUnloadsForTesting` are the
    // shared regrow's (`EngineV2RegrowHost`).

    /// Test seams: this loop's regrow kill switch (`[backend] regrow_idle_unload`).
    func setRegrowIdleUnloadForTesting(_ enabled: Bool) { regrowIdleUnloadEnabled = enabled }
    func regrowIdleUnloadForTesting() -> Bool { regrowIdleUnloadEnabled }

    /// Test seam: the last regrow's shortfall; nil when nothing fell short.
    func lastRegrowShortfallForTesting() -> Int? { lastRegrowShortfallBytes }

    /// Test seams: count a request in flight on a model, as an accepted
    /// coordinator request does (`requestToModel`), and clear it.
    func markInFlightForTesting(modelId: String, requestId: String) { requestToModel[requestId] = modelId }
    func clearInFlightForTesting(requestId: String) { requestToModel.removeValue(forKey: requestId) }

    #if DEBUG
    /// Test seams: hold `bytes` of transient MTP staging against a target no
    /// slot owns, and release it.
    func retainMTPStagingForTesting(bytes: UInt64) -> UUID {
        mtpStagingReservations.retainPreparingTarget(ObjectIdentifier(regrowStagingTestTarget), bytes: bytes)
    }
    func releaseMTPStagingForTesting(_ id: UUID) { mtpStagingReservations.releasePreparingTarget(id) }
    #endif

    #if DEBUG
    /// Test seam: a hold the regrow awaits at each `RegrowHoldPoint`; nil
    /// removes it.
    func setRegrowHoldForTesting(_ hold: (@Sendable (RegrowHoldPoint) async -> Void)?) {
        regrowHoldForTesting = hold
    }

    /// Test seams: mark a model as one a regrow is unloading, and clear it.
    func markRegrowPendingForTesting(_ modelId: String) { regrowPendingUnload.insert(modelId) }
    func clearRegrowPendingForTesting(_ modelId: String) { regrowPendingUnload.remove(modelId) }
    #endif

    /// Test seams: hold/release the re-slice gate directly, simulating an
    /// in-flight load's gated stretch — the race regression test parks a
    /// regrow behind it and asserts nothing mutates until release.
    func acquireResliceGateForTesting() async {
        await acquireResliceGate()
    }

    func releaseResliceGateForTesting() {
        releaseResliceGate()
    }

    /// Test seam: the PRODUCTION-shaped load stretch — the re-slice gate
    /// held across shrink → build → install-slot, exactly as
    /// `ensureModelLoaded` holds it. The race regression test drives this
    /// concurrently with `resliceGrowSurvivorsForTesting` to pin the gate
    /// semantics (a regrow can never interleave before the newcomer's slot
    /// is installed).
    func loadV2SlotForTesting(
        modelId: String,
        modelType: String?,
        container: MLXLMCommon.ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot
    ) async throws -> EngineV2Bridge {
        await acquireResliceGate()
        let newcomer = EngineV2NewcomerBox(container)
        let bridge: EngineV2Bridge
        do {
            bridge = try await resliceAndBuildEngineV2Slot(
                modelId: modelId,
                modelType: modelType,
                isVLM: false,
                modelDirectory: nil,
                newcomer: newcomer,
                tokenizer: tokenizer,
                sizing: sizing
            )
            modelSlots[modelId] = ModelSlot(
                engineV2: bridge,
                container: try newcomer.borrow(),
                tokenizer: tokenizer,
                sizing: sizing,
                cacheEligibleWeightHash: nil,
                isVLM: false,
                modelType: modelType,
                lastInferenceAt: .now
            )
        } catch {
            releaseResliceGate()
            throw error
        }
        releaseResliceGate()
        return bridge
    }

    func setProductionServesForTesting(_ check: (@Sendable () -> String?)?) {
        productionServesForTesting = check
    }

    func setAppliedShippingProfileForTesting(_ profile: SDKFeatureDefaults.AppliedShippingProfile?) {
        appliedShippingProfileForTesting = profile
    }

    #if DEBUG
    func setGLM5NextPublicationRefusalForTesting(
        _ refusal: (@Sendable (EngineV2Bridge) async -> String?)?
    ) {
        glm5NextPublicationRefusalForTesting = refusal
    }
    #endif

    /// Test seam: swap the spec-dec funnel so lifecycle tests can gate the
    /// MTP preparation await deterministically.
    func setSpecDecFunnelForTesting(_ funnel: SpecDecArtifactFunnel) {
        specDecFunnel = funnel
    }

    /// Test seam: install a fully-formed v2 model slot so capacity/
    /// cancellation/re-slice tests can exercise the slot-dependent paths
    /// without loading weights.
    func installModelSlotForTesting(
        modelId: String,
        container: MLXLMCommon.ModelContainer,
        tokenizer: TokenizerHandle,
        engineV2: EngineV2Bridge,
        sizing: SlotSizingSnapshot = SlotSizingSnapshot(
            weightsBytes: 0, fp16KVBytesPerToken: 0,
            maxContextLength: 0, defaultMaxTokens: 4096),
        modelType: String? = nil
    ) {
        modelSlots[modelId] = ModelSlot(
            engineV2: engineV2,
            container: container,
            tokenizer: tokenizer,
            sizing: sizing,
            cacheEligibleWeightHash: nil,
            isVLM: false,
            modelType: modelType,
            lastInferenceAt: .now
        )
    }

    func installModelBundleForTesting(
        modelId: String,
        bundle: ProviderEngineBundle,
        container: MLXLMCommon.ModelContainer,
        tokenizer: TokenizerHandle,
        sizing: SlotSizingSnapshot,
        modelType: String?
    ) {
        modelSlots[modelId] = ModelSlot(
            engineBundle: bundle,
            container: container,
            tokenizer: tokenizer,
            sizing: sizing,
            isVLM: false,
            modelType: modelType,
            lastInferenceAt: .now)
    }

    /// Test seam: remove an installed slot without the unload machinery.
    func removeModelSlotForTesting(modelId: String) {
        modelSlots.removeValue(forKey: modelId)
    }

    /// Test seam: a loaded slot's sizing snapshot (live co-residency tests
    /// recompute the fleet KV budget from real slot weights).
    func slotSizingForTesting(modelId: String) -> SlotSizingSnapshot? {
        modelSlots[modelId]?.sizing
    }

    func slotMTPStatusForTesting(modelId: String) -> MTPActivationStatus? {
        modelSlots[modelId]?.engineBundle.mtpStatus
    }

    /// Test seam: the live bridge for a loaded slot.
    func slotBridgeForTesting(modelId: String) -> EngineV2Bridge? {
        modelSlots[modelId]?.engineV2
    }

    /// Test seam: whether any live slot carries a v2 bridge (the capacity/
    /// cancellation zero-overhead guard).
    func hasEngineV2SlotsForTesting() -> Bool { hasEngineV2Slots }

    /// Test seam: the current aggregate backend capacity snapshot.
    func backendCapacityForTesting() -> BackendCapacity? { state.backendCapacity }

    func reservePendingLoadForTesting(requestID: String, bytes: UInt64) async -> Bool {
        guard requestID.hasPrefix("pending-load:"),
            let lease = await kvBudget.claimPendingLoad(
                requestID: requestID, weightBytes: bytes, minimumKVBytes: 0)
        else { return false }
        pendingLoadLeases[String(requestID.dropFirst("pending-load:".count))] = lease
        return true
    }

    func outstandingKVReservationBytesForTesting() async -> UInt64 {
        await kvBudget.outstandingReservedBytes()
    }

    func kvBudgetForTesting() -> GlobalKVCacheBudget { kvBudget }

    // MARK: - Wedge self-recovery seams

    /// Test seam: run one liveness pass with an injectable clock, so the
    /// 120s confirmed-wedge stall and the 120s recovery cooldown can be
    /// exercised without waiting (the production entry point is the
    /// capacity-refresh tick).
    func recoverWedgedEngineV2SlotsForTesting(now: ContinuousClock.Instant) async {
        await recoverWedgedEngineV2Slots(now: now)
    }

    /// Test seam: the last recovery-attempt timestamp for a model (cooldown
    /// anchor assertions).
    func engineV2LastRecoveryAtForTesting(modelId: String) -> ContinuousClock.Instant? {
        engineV2LastRecoveryAt[modelId]
    }

    /// Test seam: pre-seed the cooldown anchor (drives the second-wedge
    /// branch without a first full recovery).
    func setEngineV2LastRecoveryAtForTesting(
        modelId: String, at instant: ContinuousClock.Instant
    ) {
        engineV2LastRecoveryAt[modelId] = instant
    }
}

extension ProviderLoop {
    /// Test seam: mark a model as mid-retirement (failed self-test drain).
    func markRetiringForTesting(_ modelId: String) {
        retiringModels.insert(modelId)
    }
}

extension ProviderLoop {
    /// Test seam: replaces the selected-model recovery's no-eviction load.
    func setSelectedModelRecoveryLoadOverrideForTesting(_ load: (@Sendable (String) async throws -> Void)?) {
        selectedModelRecoveryLoadOverride = load
    }

    /// Waits for the selected-model recovery attempt in progress, if any.
    func awaitSelectedModelRecoveryAttemptForTesting() async {
        await selectedModelRecovery.attempt?.task.value
    }
}

extension ProviderLoop {
    /// Test seam: the managed Super loader and its runtime-policy environment.
    func setNemotronSuperSlotLoaderForTesting(_ loader: NemotronSuperSlotLoader,
                                              environment: [String: String]) {
        nemotronSuperSlotLoader = loader
        nemotronSuperEnvironment = environment
    }

    /// Test seam: the managed Super owner of a resident slot.
    func nemotronSuperOwnerForTesting(modelId: String) -> NemotronSuperSlotOwner? {
        modelSlots[modelId]?.modelContainer.nemotronSuper
    }

    func nemotronSuperRetainedWeightBytesForTesting() -> UInt64 { nemotronSuperRetainedWeightBytes }
}

#if DEBUG
/// The MTP staging test seams' target: an identity no slot's container owns,
/// so its bytes count as staging (`MTPStagingReservations.extraBytes`).
final class RegrowStagingTestTarget: Sendable {}
let regrowStagingTestTarget = RegrowStagingTestTarget()
#endif

#if DEBUG
/// Where a regrow awaits its test hold (`setRegrowHoldForTesting`).
enum RegrowHoldPoint: Equatable, Sendable {
    /// After a victim's ceiling 0, before its idle witness.
    case victimAtZero(String)
    /// After a pass that missed a victim, before the one re-plan.
    case replan
}
#endif

#if DEBUG
/// Answers in order; the last one repeats (`setNativeOwnersRetiredForTesting`).
final class NativeOwnersRetiredScript: @unchecked Sendable {
    private let lock = NSLock()
    private let answers: [Bool]
    private var given = 0
    init(_ answers: [Bool]) { self.answers = answers.isEmpty ? [true] : answers }
    func next() -> Bool {
        lock.withLock {
            defer { given += 1 }
            return answers[min(given, answers.count - 1)]
        }
    }
}
#endif
