import Foundation
import Testing

@testable import ProviderCore

@Suite("Provider OOM containment loop wiring")
struct OOMContainmentLoopTests {
    private static let hardware = HardwareInfo(
        machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
        memoryGb: 64, memoryAvailableGb: 60,
        cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40, memoryBandwidthGbs: 546)

    private func makeLoop(enabled: Bool) async throws -> (ProviderLoop, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oom-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: Self.hardware,
            models: [],
            config: ProviderConfig(
                provider: ProviderSettings(name: "oom-loop-test", oomContainment: enabled),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)))
        let loop = try ProviderLoop(config: config, attestationSigner: nil)
        await loop.setDaemonStateFileForTesting(root.appendingPathComponent("daemon-state.json"))
        return (loop, root)
    }

    private func policy() -> OOMContainmentPolicy {
        OOMContainmentPolicy(
            warningAvailableBytes: 1_000, criticalAvailableBytes: 500,
            reclaimIntervalMs: 100, recoveryHoldMs: 1_000, guardedHoldMs: 2_000,
            containAfterMs: 500, shedRetryAfterMs: 300, sampleIntervalMs: 100,
            crashloopWindowMs: 600_000, crashloopThreshold: 2,
            baseBackoffMs: 5_000, maxBackoffMs: 20_000)
    }

    private func sample(_ nowMs: Int64, availableBytes: UInt64) -> OOMMemorySample {
        OOMMemorySample(
            nowMs: nowMs, kernelLevel: .normal, availableBytes: availableBytes,
            physicalBytes: 64 * 1024 * 1024 * 1024, footprintBytes: 10_000_000,
            mlxActiveBytes: 5_000_000, mlxPeakBytes: 8_000_000, mlxCacheBytes: 2_000_000)
    }

    @Test func switchOffKeepsContainmentGateInert() async throws {
        let (loop, root) = try await makeLoop(enabled: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = ProviderConfig(provider: ProviderSettings(name: "oom-loop-test"))
        #expect(OOMContainment.isEnabled(config: config, environment: [:]))
        #expect(!OOMContainment.isEnabled(config: config, environment: [OOMContainment.environmentKey: "0"]))

        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            private var messages: [OutboundMessage] = []
            func append(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
            var all: [OutboundMessage] { lock.withLock { messages } }
        }
        let capture = Capture()
        let rejected = await loop.rejectIfOOMContainment(
            requestId: "req-off",
            send: SendHandle { capture.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(!rejected)
        #expect(capture.all.isEmpty)
        #expect(await loop.oomContainmentSnapshotForTesting() == nil)
    }

    @Test func sheddingControllerRefusesAdmissionAndRecoveryResumes() async throws {
        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            private var messages: [OutboundMessage] = []
            func append(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
            var all: [OutboundMessage] { lock.withLock { messages } }
        }

        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = OOMContainmentClock.monotonicNowMs()
        let controller = OOMContainmentController(policy: policy(), nowMs: base)
        let shedding = controller.tick(sample(base, availableBytes: 300))
        #expect(shedding.state == .shedding)
        await loop.setOOMContainmentForTesting(controller)
        await loop.holdActiveRequestForOOMContainmentTest("active-request")

        let capture = Capture()
        let rejected = await loop.rejectIfOOMContainment(
            requestId: "req-shed",
            send: SendHandle { capture.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(rejected)
        #expect(capture.all.count == 1)
        guard case .inferenceError(let id, let failure, _) = capture.all.first else {
            Issue.record("expected an inference error refusal")
            return
        }
        #expect(id == "req-shed")
        #expect(failure.code == .capacity)
        #expect(failure.statusCode == 503)
        #expect(failure.errorReason == .draining)
        #expect(failure.retryAfterMs == 300)
        #expect(failure.shedReason == .memory)
        #expect(await loop.acceptedLifecycleRequests.contains("active-request"))
        #expect(await loop.lifecycleRemaining == 1)

        _ = controller.tick(sample(base + 1_000, availableBytes: 10_000))
        #expect(controller.snapshot().state == .recovering)
        let stillRejected = await loop.rejectIfOOMContainment(
            requestId: "req-recovering",
            send: SendHandle { capture.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(stillRejected)
        #expect(capture.all.count == 2)

        _ = controller.tick(sample(base + 2_000, availableBytes: 10_000))
        #expect(controller.snapshot().state == .guarded)
        let afterRecovery = Capture()
        let allowed = await loop.rejectIfOOMContainment(
            requestId: "req-recovered",
            send: SendHandle { afterRecovery.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(!allowed)
        #expect(afterRecovery.all.isEmpty)
    }

    @Test func currentSampleUsesMaxHeadroomWhenSamplingFails() {
        let sampled = ProviderLoop.currentOOMMemorySample(
            kernelOverride: .normal,
            availableBytesProvider: { nil })
        #expect(sampled.availableBytes == .max)
        #expect(sampled.kernelLevel == .normal)
        let policy = OOMContainmentPolicy.standard(physicalBytes: 64 * 1024 * 1024 * 1024)
        #expect(policy.severity(kernelLevel: sampled.kernelLevel, availableBytes: sampled.availableBytes) == .nominal)
    }

    @Test func containmentMonitorUpdatesHeartbeatPressureLevelAndTicksController() async throws {
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = OOMContainmentClock.monotonicNowMs()
        let controller = OOMContainmentController(policy: policy(), nowMs: base)
        let monitor = await loop.makeOOMContainmentMonitor(
            controller: controller,
            pressureSignalsOn: false,
            sampleBuilder: { level in
                OOMMemorySample(
                    nowMs: base + 100,
                    kernelLevel: level,
                    availableBytes: 10_000,
                    physicalBytes: 64 * 1024 * 1024 * 1024)
            })
        #expect(loop.lastMemoryPressureLevel.value == .normal)

        monitor.handle(.warning)
        #expect(loop.lastMemoryPressureLevel.value == .warning)
        #expect(controller.snapshot().state == .guarded)

        monitor.handle(.critical)
        #expect(loop.lastMemoryPressureLevel.value == .critical)
        #expect(controller.snapshot().state == .shedding)
    }

    #if DEBUG
    private func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Regression for [CARBON-P1-1] case (a): an accepted request parked inside
    /// `ensureModelLoaded` (`requestToModel` set, not yet in `inflightTasks`)
    /// must not silently drop its terminal when OOM containment cancels active
    /// work — it must emit retryable `503 draining` (`Self.drainRefusal`) once
    /// the load wait resumes.
    @Test func containmentCancellationEmits503DrainingForRequestParkedInModelLoad() async throws {
        let h = try await MeFirstGiveWayTests.harness(meFirst: false)
        let loop = h.loop
        let model = MeFirstGiveWayTests.model
        await loop.setAfterTokenRegisteredForTesting { id in
            guard id == "parked-load" else { return }
            await loop.beginParkedModelLoadForOOMContainmentTest(modelId: model)
        }

        let parked = Task { try await h.send("parked-load") }
        try #require(await waitUntil { await loop.loadingWaiterCountForOOMContainmentTest(modelId: model) == 1 },
                     "request parked inside ensureModelLoaded")
        #expect(await !loop.hasInflightTaskForTesting("parked-load"))

        await loop.cancelAllInflightForOOMContainment()
        await loop.finishParkedModelLoadForOOMContainmentTest(modelId: model)
        try await parked.value

        #expect(h.gaveWay("parked-load"), "parked request must emit single 503 draining terminal, not drop silently")
        #expect(h.outbound.contentFrames(for: "parked-load", decryptingWith: h.sender) == 0)
        #expect(h.engine.submittedCount == 0)
        #expect(await !loop.hasInflightTaskForTesting("parked-load"))
        await h.remove()
    }

    /// Regression for [CARBON-P1-1] cases (b) & (c): on a live coordinator
    /// WebSocket, OOM containment cancellation must:
    /// - emit retryable `503 draining` (not unverified `499 cancelled`) for
    ///   in-flight pre-output requests;
    /// - settle already-streaming requests via `inference_complete` with
    ///   partial usage under `.stoppedOnThisMac`; and
    /// - preserve engine-v2 recovery pins without wiping live tracking maps.
    @Test func containmentCancellationSeparatesPreOutput503FromStreamingCompletionAndPreservesPins() async throws {
        let h = try await MeFirstGiveWayTests.harness(meFirst: false, slots: 2)
        let loop = h.loop
        let recoveryPin = ProviderLoop.engineV2RecoveryPinPrefix + MeFirstGiveWayTests.model
        await loop.setRecoveryPinForOOMContainmentTest(recoveryPin, modelId: MeFirstGiveWayTests.model)

        try await h.network("streaming")
        try await h.network("pre-output")
        h.engine.token(0)
        try #require(await waitUntil { h.outbound.contentFrames(for: "streaming", decryptingWith: h.sender) == 1 },
                     "streaming request emitted first token")

        await loop.cancelAllInflightForOOMContainment()

        #expect(await waitUntil { h.gaveWay("pre-output") },
                "in-flight pre-output request must emit 503 draining, not 499 cancelled")
        #expect(h.outbound.contentFrames(for: "pre-output", decryptingWith: h.sender) == 0)

        #expect(await waitUntil { h.outbound.completed(for: "streaming") },
                "already-streaming request must settle via inference_complete under stoppedOnThisMac")
        #expect(h.outbound.terminals(for: "streaming") == 1)
        #expect(h.outbound.failure(for: "streaming") == nil)
        #expect(h.outbound.contentFrames(for: "streaming", decryptingWith: h.sender) == 1)
        #expect(h.outbound.sealedUsage(for: "streaming") != nil)

        #expect(await loop.hasModelReservationForOOMContainmentTest(recoveryPin),
                "engine-v2 recovery pin must not be wiped on live containment pass")
        await h.remove()
    }
    #endif
}

private extension ProviderLoop {
    func holdActiveRequestForOOMContainmentTest(_ id: String) {
        acceptedLifecycleRequests.insert(id)
    }

    func setRecoveryPinForOOMContainmentTest(_ pin: String, modelId: String) {
        requestToModel[pin] = modelId
    }

    func hasModelReservationForOOMContainmentTest(_ id: String) -> Bool {
        requestToModel[id] != nil
    }

    func beginParkedModelLoadForOOMContainmentTest(modelId: String) {
        if let slot = modelSlots.removeValue(forKey: modelId) {
            modelSlots["__oom-containment-stash__:\(modelId)"] = slot
        }
        modelsLoading.insert(modelId)
    }

    func loadingWaiterCountForOOMContainmentTest(modelId: String) -> Int {
        loadingWaiters[modelId]?.count ?? 0
    }

    func finishParkedModelLoadForOOMContainmentTest(modelId: String) {
        modelsLoading.remove(modelId)
        if let slot = modelSlots.removeValue(forKey: "__oom-containment-stash__:\(modelId)") {
            modelSlots[modelId] = slot
        }
        let waiters = loadingWaiters.removeValue(forKey: modelId) ?? []
        for waiter in waiters { waiter.resume() }
    }
}
