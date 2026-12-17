// Copyright © 2026 Eigen Labs.
// Unit tests for v0.10.28 Provider Autopilot v2 swap-safety fixes (P0-1..P0-4,
// P1-1..P1-3): inventory withdrawal under active lease, 0 ms swap-start
// heartbeats, WorkFIFO warm-direct & pre-decrypt fencing, mid-unload prefix
// cache snapshot filtering & scan-ready notifications, pending publication
// retirement busy gating, and surviving-slot idle Metal residency pause/resume.

import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

@Suite("v28 Autopilot v2 Swap Safety", .serialized)
struct V28AutopilotSwapSafetyTests {
    private typealias Fixture = AutopilotPlacementFixture

    // MARK: - P0-1: withdrawInactiveAutopilotModels under active lease & reserve relax

    @Test("P0-1: withdrawInactiveAutopilotModels drops unloaded & failed-load inventory even while lease is active")
    func withdrawInactiveDropsNonResidentUnderActiveLease() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary, Fixture.spare])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.activateAutopilotForTesting()
        await loop.restoreAutopilotResidentModels()

        // Resident non-ordinary inventory stays advertised while lease is active.
        #expect(await loop.isModelAdvertised(Fixture.spare))
        #expect(await loop.isModelAdvertised(Fixture.inventory) == false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // Simulate a failed target load: prepareAutopilotTarget published
        // `Fixture.inventory` into `advertisedModels`, then the command failed
        // without installing a slot while the control lease remains active.
        await loop.advertiseInventoryWithoutSlotForTesting(Fixture.inventory)
        #expect(await loop.isModelAdvertised(Fixture.inventory))
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)

        // Withdrawing inactive models under an active lease drops the
        // non-resident inventory target and restores warm-direct WorkFIFO,
        // while keeping the resident inventory slot advertised.
        let withdrew = await loop.withdrawInactiveAutopilotModels()
        #expect(withdrew == true)
        #expect(await loop.isModelAdvertised(Fixture.inventory) == false)
        #expect(await loop.isModelAdvertised(Fixture.spare) == true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // Unloading the resident inventory model under an active lease also
        // withdraws it via reconcileAutopilotPlacements() so warm-direct stays on.
        let unloaded = await loop.unloadModel(Fixture.spare)
        #expect(unloaded == true)
        #expect(await loop.modelAutopilotEnabled == true)
        #expect(await loop.isModelAdvertised(Fixture.spare) == false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)
    }

    @Test("P0-1: withdrawInactiveAutopilotModels preserves active command load target until command clears")
    func withdrawInactivePreservesActiveLoadTarget() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.activateAutopilotForTesting()
        let command = Fixture.command("active-load", load: Fixture.inventory)
        await loop.installSwapSafetyCommandForTesting(command)
        await loop.advertiseInventoryWithoutSlotForTesting(Fixture.inventory)

        #expect(await loop.withdrawInactiveAutopilotModels() == false)
        #expect(await loop.isModelAdvertised(Fixture.inventory) == true)

        await loop.installSwapSafetyCommandForTesting(nil)
        #expect(await loop.withdrawInactiveAutopilotModels() == true)
        #expect(await loop.isModelAdvertised(Fixture.inventory) == false)
    }

    @Test("P0-1: clearAutopilotControl relaxes activation reserve after withdrawing non-ordinary inventory")
    func clearAutopilotControlRelaxesActivationReserve() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary, Fixture.spare])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.activateAutopilotForTesting()
        await loop.restoreAutopilotResidentModels()
        #expect(await loop.isModelAdvertised(Fixture.spare))

        let withdrew = await loop.clearAutopilotControl(relaxReserveAsync: false)
        #expect(withdrew == true)
        #expect(await loop.isModelAdvertised(Fixture.spare) == false)
        await loop.relaxAutopilotReserveAfterWithdrawal()
        let expectedReserve = await loop.resolvedActivationReserveBytes
        let actualReserve = await loop.kvBudget.memoryHeadroomSnapshot().activationReserveBytes
        #expect(actualReserve == expectedReserve)
    }

    // MARK: - P0-2: loadTransitionActive & urgent swap-start edges

    @Test("P0-2: updateAggregateCapacity sets loadTransitionActive during autopilot command or unload")
    func loadTransitionActiveReflectsAutopilotAndUnload() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.updateAggregateCapacity()
        #expect(await loop.state.backendCapacity?.loadTransitionActive == false)

        // Active Autopilot command sets loadTransitionActive = true and marks slots "reloading".
        await loop.installSwapSafetyCommandForTesting(Fixture.command("swap", unload: [Fixture.ordinary]))
        await loop.updateAggregateCapacity()
        let duringSwap = try #require(await loop.state.backendCapacity)
        #expect(duringSwap.loadTransitionActive == true)
        #expect(duringSwap.slots.first?.state == "reloading")

        await loop.installSwapSafetyCommandForTesting(nil)
        await loop.markUnloadingForTesting(Fixture.ordinary, true)
        await loop.updateAggregateCapacity()
        #expect(await loop.state.backendCapacity?.loadTransitionActive == true)

        await loop.markUnloadingForTesting(Fixture.ordinary, false)
        await loop.updateAggregateCapacity()
        #expect(await loop.state.backendCapacity?.loadTransitionActive == false)
    }

    @Test("P0-2: swap-start reloading, slot removal, and loadTransitionActive false->true bypass throttle at 0 ms")
    func urgentSwapStartEdgesBypassThrottle() {
        let idleA = BackendSlotCapacity(
            model: "model-a", state: "idle", numRunning: 0, numWaiting: 0,
            activeTokens: 0, maxTokensPotential: 0, activeTokenBudgetUsed: 0,
            activeTokenBudgetMax: 16_000, queuedTokenBudget: 0)
        let idleB = BackendSlotCapacity(
            model: "model-b", state: "idle", numRunning: 0, numWaiting: 0,
            activeTokens: 0, maxTokensPotential: 0, activeTokenBudgetUsed: 0,
            activeTokenBudgetMax: 16_000, queuedTokenBudget: 0)
        let reloadingA = BackendSlotCapacity(
            model: "model-a", state: "reloading", numRunning: 0, numWaiting: 0,
            activeTokens: 0, maxTokensPotential: 0, activeTokenBudgetUsed: 0,
            activeTokenBudgetMax: 16_000, queuedTokenBudget: 0)

        let base = BackendCapacity(
            slots: [idleA, idleB], gpuMemoryActiveGb: 2, gpuMemoryPeakGb: 2,
            gpuMemoryCacheGb: 0, totalMemoryGb: 64, loadTransitionActive: false)
        let swapStart = BackendCapacity(
            slots: [reloadingA, idleB], gpuMemoryActiveGb: 2, gpuMemoryPeakGb: 2,
            gpuMemoryCacheGb: 0, totalMemoryGb: 64, loadTransitionActive: true)
        let slotRemoved = BackendCapacity(
            slots: [idleA], gpuMemoryActiveGb: 1, gpuMemoryPeakGb: 2,
            gpuMemoryCacheGb: 0, totalMemoryGb: 64, loadTransitionActive: false)

        #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: base, current: swapStart))
        #expect(CapacityHeartbeatMateriality.isUrgentAvailabilityEdge(previous: base, current: slotRemoved))

        // Verify throttle bypass immediately after a 0 ms running -> idle send.
        var throttle = CapacityHeartbeatThrottle()
        let t0 = ContinuousClock.Instant.now
        #expect(throttle.noteMaterialChange(now: t0, urgent: true) == .sendNow)
        let t1 = t0.advanced(by: .milliseconds(5))
        #expect(throttle.noteMaterialChange(now: t1, urgent: true) == .sendNow)
    }

    // MARK: - P0-3: Warm-direct WorkFIFO fencing & pre-decrypt fast-reject

    @Test("P0-3: canAdmitInWorkFIFOWarmDirect fences all Autopilot and lifecycle transition states")
    func warmDirectWorkFIFOFencesLifecycleStates() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 1. autopilotCommand != nil
        await loop.installSwapSafetyCommandForTesting(Fixture.command("fence", unload: [Fixture.ordinary]))
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.installSwapSafetyCommandForTesting(nil)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 2. state.refusingNewWork
        await loop.setRefusingNewWorkForTesting(true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.setRefusingNewWorkForTesting(false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 3. modelSwitchTask != nil
        await loop.setModelSwitchFenceForTesting(true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.setModelSwitchFenceForTesting(false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 4. !mtpAdmissionDrains.isEmpty
        let drainOwner = UUID()
        await loop.setMTPDrainFenceForTesting(Fixture.ordinary, owner: drainOwner, active: true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.setMTPDrainFenceForTesting(Fixture.ordinary, owner: drainOwner, active: false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 5. !retiringModels.isEmpty
        await loop.setRetiringFenceForTesting(Fixture.ordinary, active: true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.setRetiringFenceForTesting(Fixture.ordinary, active: false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 6. !regrowPendingUnload.isEmpty
        await loop.setRegrowPendingFenceForTesting(Fixture.ordinary, active: true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.setRegrowPendingFenceForTesting(Fixture.ordinary, active: false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        // 7. isReslicing
        await loop.setReslicingFenceForTesting(true)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        await loop.setReslicingFenceForTesting(false)
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)
    }

    @Test("P0-3: handleInferenceRequest short-circuits before NaCl decrypt while autopilotCommand is active")
    func preDecryptFastRejectDuringAutopilotSwap() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.installSwapSafetyCommandForTesting(Fixture.command("swap", unload: [Fixture.ordinary]))

        let recorder = SwapInferenceErrorRecorder()
        // Pass nil senderPublicKey and garbage ciphertext: if pre-decrypt
        // fast-reject were missing, this would return `.invalidRequest` (400).
        await loop.handleInferenceRequest(
            requestId: "req-during-swap",
            ciphertext: Data("not-valid-ciphertext".utf8),
            senderPublicKey: nil,
            cacheReceiptNonce: nil,
            authenticatedCacheScope: nil,
            send: SendHandle(recorder.record))

        let failure = try #require(recorder.failures.first)
        #expect(failure.code == .capacity)
        #expect(failure.statusCode == 503)
        #expect(recorder.accepted == 0)
        await loop.installSwapSafetyCommandForTesting(nil)
    }

    // MARK: - P0-4: Mid-unload prefix-cache filtering & SSDPrefixCache scan-ready notification

    @Test("P0-4: publishLoadedPrefixCacheSnapshot drops unloading slots before store close so cacheClosed never leaks")
    func unloadDropsPrefixCacheSourceBeforeClose() async throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("v28-p04-unload-\(UUID().uuidString)", isDirectory: true)
        let modelDir = root.appendingPathComponent("model-a", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let kek = SymmetricKey(size: .bits256)
        let cache = makeAttentionCache(modelId: Fixture.ordinary, dir: modelDir, root: root, kek: kek)
        cache.scanOnDisk()

        let fixture = try await Fixture.make(resident: [])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        let bridge = EngineV2Bridge(
            engine: InertStubEngine(),
            modelId: Fixture.ordinary,
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            eosTokenIds: [],
            ssdPrefixCache: cache,
            prefixCacheStatus: PrefixCacheModelStatus(
                modelId: Fixture.ordinary, backend: .contiguous, replayStrategy: .direct,
                state: .ready, reason: .ready))
        await loop.modelLoadingInstallSlot(Fixture.ordinary, bridge: bridge, weightsBytes: 1 << 30)
        await loop.publishLoadedPrefixCacheSnapshot()

        // Before unloading: status is published and healthy.
        let before = await loop.state.prefixCacheV2Advertisement()
        #expect(before.statuses.contains { $0.modelId == Fixture.ordinary && $0.detail != .cacheClosed })

        // Mark unloading and republish BEFORE closing the cache (mirrors unloadModel).
        await loop.markUnloadingForTesting(Fixture.ordinary, true)
        await loop.publishLoadedPrefixCacheSnapshot()
        cache.close()

        // Heartbeat advertisement after close must NOT contain `.cacheClosed` error!
        let duringUnload = await loop.state.prefixCacheV2Advertisement()
        #expect(duringUnload.statuses.contains { $0.modelId == Fixture.ordinary } == false)
        #expect(duringUnload.statuses.contains { $0.detail == .cacheClosed } == false)
        await loop.markUnloadingForTesting(Fixture.ordinary, false)
        await bridge.shutdown()
    }

    @Test("P0-4: SSDPrefixCache.scanOnDisk() notifies registered observers and EngineV2Runtime.prefixCacheReadyUpdates")
    func scanOnDiskNotifiesReadyObserversAndRuntime() async throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("v28-p04-scan-\(UUID().uuidString)", isDirectory: true)
        let modelDir = root.appendingPathComponent("model-scan", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let kek = SymmetricKey(size: .bits256)
        let cache = makeAttentionCache(modelId: "scan-model", dir: modelDir, root: root, kek: kek)

        let directCounter = ScanReadyCounter()
        let observer = cache.addOnScanReadyObserver {
            directCounter.increment()
        }
        #expect(observer.alreadyReady == false)

        let runtime = EngineV2Runtime()
        let bridge = EngineV2Bridge(
            engine: InertStubEngine(),
            modelId: "scan-model",
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            eosTokenIds: [],
            ssdPrefixCache: cache)
        await runtime.register(modelId: "scan-model", bridge: bridge)

        let stream = runtime.prefixCacheReadyUpdates.changes()
        var iterator = stream.makeAsyncIterator()
        // Drain the initial subscription bootstrap signal.
        _ = await iterator.next()

        let notified = Task {
            _ = await iterator.next()
            return true
        }
        cache.scanOnDisk()
        #expect(directCounter.count == 1)
        #expect(await notified.value == true)

        // Calling scanOnDisk() again when already ready still works cleanly;
        // observer removal prevents further callbacks.
        cache.removeOnScanReadyObserver(token: observer.token)
        _ = await runtime.unregister(modelId: "scan-model")
        await bridge.shutdown()
    }

    // MARK: - P1-1: Pending publication retirement blocks Autopilot as inflight_work

    @Test("P1-1: pending post-terminal publication retirement marks Autopilot busy with inflight_work")
    func pendingPublicationRetirementBlocksAutopilot() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary, Fixture.spare])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.activateAutopilotForTesting()

        let bridge = try #require(await loop.slotBridgeForTesting(Fixture.spare))
        #expect(bridge.hasPendingPublicationRetirement == false)
        #expect(await loop.autopilotBusyReasons().isEmpty)

        // Simulate post-terminal retirement window (client terminal delivered,
        // hasInflightWork == false, pump still awaiting nativeRetirement + KV release).
        bridge.pendingPublicationRetirements.begin()
        #expect(bridge.hasPendingPublicationRetirement == true)
        #expect(await loop.hasInflightWork == false)
        #expect(await loop.autopilotBusyReasons() == [.inflightWork])

        let refused = await loop.runAutopilotCommandForTesting(
            Fixture.command("busy-pub-retire", unload: [Fixture.spare]))
        #expect(refused?.status == .failed)
        #expect(refused?.error == "provider_busy")
        #expect(refused?.detail == "inflight_work")

        // Clearing retirement allows Autopilot to proceed cleanly.
        bridge.pendingPublicationRetirements.end()
        #expect(bridge.hasPendingPublicationRetirement == false)
        #expect(await loop.autopilotBusyReasons().isEmpty)
    }

    // MARK: - P1-2: reconcileAutopilotPlacements cleans up non-resident inventory before reserve relax

    @Test("P1-2: reconcileAutopilotPlacements withdraws non-resident inventory even when adopted and hold sets are empty")
    func reconcileAutopilotPlacementsWithdrawsWithoutAdoptionsOrHolds() async throws {
        let fixture = try await Fixture.make(resident: [Fixture.ordinary, Fixture.spare])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.activateAutopilotForTesting()
        await loop.restoreAutopilotResidentModels()
        #expect(await loop.autopilotPlacementsForTesting.adopted.isEmpty)
        #expect(await loop.autopilotPlacementsForTesting.held.isEmpty)
        #expect(await loop.isModelAdvertised(Fixture.spare) == true)

        // Simulate slot removal (as in finishNemotronSuperRetirement / unloadModel)
        // followed by reconcileAutopilotPlacements() before reserve relaxation.
        await loop.removeSlotOnlyForTesting(Fixture.spare)
        await loop.reconcileAutopilotPlacements()
        #expect(await loop.isModelAdvertised(Fixture.spare) == false)
    }

    // MARK: - P1-3: IdleResidencyHeartbeat pauses on surviving slots during swap/load and resumes cleanly

    @Test("P1-3: surviving slots pause IdleResidencyHeartbeat during Autopilot swap or model load and resume after")
    func idleResidencyHeartbeatPausesDuringSwapAndLoad() async throws {
        let kinds = [CBv2LayerKind(attention: .full, headDim: 64, valueHeadDim: 32, kvHeads: 1, queryHeads: 1)]
        let engine = EngineV2(
            model: SwapSafetyNeverForwardModel(),
            layerKinds: kinds,
            backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: 1 << 20, kvDType: .float32)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: kinds))
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: Fixture.ordinary,
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            eosTokenIds: [])
        #expect(await bridge.adoptIdleResidencyHeartbeat(.milliseconds(1000)) == true)
        #expect(engineHeartbeatNanos(engine) == 1_000_000_000)

        let fixture = try await Fixture.make(resident: [])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.modelLoadingInstallSlot(Fixture.ordinary, bridge: bridge, weightsBytes: 1 << 30)

        // Active Autopilot command pauses surviving slot's heartbeat.
        await loop.installSwapSafetyCommandForTesting(Fixture.command("swap-hb", unload: [Fixture.spare]))
        await loop.syncIdleResidencyHeartbeatSuppression()
        #expect(engineHeartbeatNanos(engine) == 0)
        #expect(await bridge.idleResidencyHeartbeat == .milliseconds(1000))
        #expect(await bridge.idleResidencyHeartbeatPaused == true)

        // While isLoadingAny is also true, clearing autopilotCommand keeps it paused.
        await loop.setLoadingAnyForTesting(true)
        await loop.installSwapSafetyCommandForTesting(nil)
        await loop.syncIdleResidencyHeartbeatSuppression()
        #expect(engineHeartbeatNanos(engine) == 0)
        #expect(await bridge.idleResidencyHeartbeatPaused == true)

        // Once both autopilotCommand == nil and isLoadingAny == false, heartbeat resumes cleanly.
        await loop.setLoadingAnyForTesting(false)
        await loop.syncIdleResidencyHeartbeatSuppression()
        #expect(engineHeartbeatNanos(engine) == 1_000_000_000)
        #expect(await bridge.idleResidencyHeartbeatPaused == false)

        await bridge.shutdown()
        #expect(engineHeartbeatNanos(engine) == 0)
    }

    // MARK: - Helpers

    private func engineHeartbeatNanos(_ engine: EngineV2) -> UInt64 {
        let loop = engine.loopForTesting
        return loop.onEngineQueueSync { loop.idleHeartbeatNanos }
    }

    private func makeAttentionCache(
        modelId: String, dir: URL, root: URL, kek: SymmetricKey
    ) -> SSDPrefixCache {
        let config = SSDPrefixCache.Config(
            modelId: modelId,
            promptContractID: "test-contract",
            weightHash: Fixture.weightHash,
            blockSize: 16,
            adoptionBoundTokens: 0,
            layoutEpoch: "test-epoch",
            root: dir,
            dedicatedRoot: root,
            ttlSeconds: 900,
            minEffectiveTokens: 16,
            maxStageBytes: 1 << 24,
            maxStageMillis: 1_000_000,
            nowSeconds: { 1_700_000_000 })
        return SSDPrefixCache(
            config: config,
            kekKey: kek,
            kvBudget: nil,
            diskBudget: SSDDiskBudget(),
            maxWriteBytesPerDay: 0,
            strictFsync: false,
            diskBudgetBytes: { 1 << 30 })
    }
}

private final class SwapInferenceErrorRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedAccepted = 0
    private var recordedFailures: [InferenceFailure] = []

    func record(_ message: OutboundMessage) {
        lock.withLock {
            switch message {
            case .inferenceAccepted:
                recordedAccepted += 1
            case .inferenceError(_, let failure, _):
                recordedFailures.append(failure)
            default:
                break
            }
        }
    }

    var accepted: Int { lock.withLock { recordedAccepted } }
    var failures: [InferenceFailure] { lock.withLock { recordedFailures } }
}

private final class ScanReadyCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class SwapSafetyNeverForwardModel: CBv2SteppableModel {
    func forward(tokens: MLXArray, caches: [CBv2AttendingLayerCache]) -> MLXArray {
        preconditionFailure("an idle engine never builds a model graph")
    }
}

private extension ProviderLoop {
    func advertiseInventoryWithoutSlotForTesting(_ id: String) {
        if let model = autopilotInventoryModels[id] {
            advertisedModels[id] = model
        }
    }

    func installSwapSafetyCommandForTesting(_ command: ModelAutopilotCommand?) {
        autopilotCommand = command
    }

    func markUnloadingForTesting(_ id: String, _ unloading: Bool) {
        if unloading {
            modelsUnloading.insert(id)
        } else {
            modelsUnloading.remove(id)
        }
    }

    func setRefusingNewWorkForTesting(_ value: Bool) {
        state.refusingNewWork = value
    }

    func setModelSwitchFenceForTesting(_ active: Bool) {
        modelSwitchTask = active ? Task { ProviderModelSwitchStatus() } : nil
    }

    func setMTPDrainFenceForTesting(_ id: String, owner: UUID, active: Bool) {
        if active {
            mtpAdmissionDrains.begin(id, owner: owner)
        } else {
            mtpAdmissionDrains.end(id, owner: owner)
        }
    }

    func setRetiringFenceForTesting(_ id: String, active: Bool) {
        if active {
            retiringModels.insert(id)
        } else {
            retiringModels.remove(id)
        }
    }

    func setRegrowPendingFenceForTesting(_ id: String, active: Bool) {
        if active {
            regrowPendingUnload.insert(id)
        } else {
            regrowPendingUnload.remove(id)
        }
    }

    func setReslicingFenceForTesting(_ active: Bool) {
        isReslicing = active
    }

    func setLoadingAnyForTesting(_ active: Bool) {
        isLoadingAny = active
    }

    func slotBridgeForTesting(_ id: String) -> EngineV2Bridge? {
        modelSlots[id]?.engineV2
    }

    func removeSlotOnlyForTesting(_ id: String) {
        modelSlots.removeValue(forKey: id)
    }
}
