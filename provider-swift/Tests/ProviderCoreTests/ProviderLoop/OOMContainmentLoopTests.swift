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

    private func makeLoop(
        enabled: Bool, role: ProviderExecutionRole = .solo
    ) async throws -> (ProviderLoop, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oom-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: Self.hardware,
            models: [],
            config: ProviderConfig(
                provider: ProviderSettings(name: "oom-loop-test", oomContainment: enabled),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)),
            executionRole: role)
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

    /// A client on the loop's state, as in production. 60 s between baseline
    /// heartbeats: any other heartbeat it sends is an event heartbeat.
    private func makeClient(
        _ loop: ProviderLoop, url: String = "ws://127.0.0.1:0/unused"
    ) async -> CoordinatorClient {
        CoordinatorClient(
            config: CoordinatorClientConfig(
                url: url, hardware: Self.hardware, models: [], backendName: "mlx-swift",
                heartbeatInterval: 60, publicKey: "cHVibGlj"),
            stats: AtomicProviderStats(), state: await loop.state, liveAPNsToken: { nil })
    }

    private func heartbeat(_ client: CoordinatorClient) async throws -> [String: Any] {
        let json = try #require(await client.buildHeartbeatJSON())
        return try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func refuses(_ loop: ProviderLoop) async -> Bool {
        await loop.rejectIfOOMContainment(
            requestId: "req-\(UUID().uuidString)", send: SendHandle { _ in },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
    }

    @Test func theHeartbeatSaysDrainingExactlyWhileAdmissionIsRefused() async throws {
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = await makeClient(loop)
        let state = await loop.state
        state.warmModels = ["org/loaded"]
        let base = OOMContainmentClock.monotonicNowMs()
        let controller = OOMContainmentController(policy: policy(), nowMs: base)
        await loop.setOOMContainmentForTesting(controller)
        await loop.reportMemoryRefusalsInHeartbeat(from: controller, environment: [:])
        await loop.holdActiveRequestForOOMContainmentTest("active-request")

        // Calm, short, shedding, recovering, short again, one tick before the
        // hold ends, and after it.
        let steps: [(at: Int64, available: UInt64, state: OOMContainmentState)] = [
            (0, 10_000, .nominal), (100, 800, .guarded), (200, 300, .shedding),
            (300, 10_000, .recovering), (1_200, 10_000, .recovering), (1_250, 300, .shedding),
            (1_300, 10_000, .recovering), (2_299, 10_000, .recovering), (2_300, 10_000, .guarded),
        ]
        for step in steps {
            _ = controller.tick(sample(base + step.at, availableBytes: step.available))
            #expect(controller.snapshot().state == step.state, "at \(step.at)")
            let refused = await refuses(loop)
            for active in [false, true] {
                state.inferenceActive = active
                let sent = try await heartbeat(client)
                #expect(sent["status"] as? String == (refused ? "draining" : active ? "serving" : "idle"),
                        "at \(step.at)")
                #expect(sent["busy_reason"] == nil)
                #expect(sent["warm_models"] as? [String] == ["org/loaded"])
            }
            #expect(refused == (step.state == .shedding || step.state == .recovering))
            // Not a drain: running and local requests go on, nothing prepares to leave.
            #expect(!state.refusingNewWork && !state.ownerPausesPublic)
            #expect(await !loop.isDraining)
            #expect(await !loop.isShuttingDown)
            #expect(await loop.acceptedLifecycleRequests.contains("active-request"))
        }
    }

    @Test func theHeartbeatSaysDrainingDuringTheCrashLoopWaitAtStart() async throws {
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = await makeClient(loop)
        let controller = OOMContainmentController(
            policy: policy(), startupBackoffMs: 600_000, nowMs: OOMContainmentClock.monotonicNowMs())
        await loop.setOOMContainmentForTesting(controller)
        await loop.reportMemoryRefusalsInHeartbeat(from: controller, environment: [:])
        #expect(await refuses(loop))
        #expect(try await heartbeat(client)["status"] as? String == "draining")
    }

    @Test(arguments: [ProviderExecutionRole.solo, .clusterMember])
    func theSwitchAndAPairKeepTheEarlierHeartbeat(role: ProviderExecutionRole) async throws {
        let (loop, root) = try await makeLoop(enabled: true, role: role)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = OOMContainmentClock.monotonicNowMs()
        let controller = OOMContainmentController(policy: policy(), nowMs: base)
        await loop.setOOMContainmentForTesting(controller)
        await loop.reportMemoryRefusalsInHeartbeat(
            from: controller,
            environment: role == .solo ? [OOMContainment.heartbeatEnvironmentKey: "0"] : [:])
        _ = controller.tick(sample(base, availableBytes: 300))
        #expect(await refuses(loop))
        let state = await loop.state
        #expect(state.memoryProtectionRefuses == nil)
        #expect(!state.refusingDarkbloomWork)
    }

    /// The production wiring: a kernel `critical` event refuses new work and
    /// tells the coordinator at once, with one heartbeat.
    @Test func aCriticalEventTellsTheCoordinatorOnceAndAtOnce() async throws {
        let mock = MockCoordinator()
        let url = try await mock.start()
        defer { Task { await mock.shutdown() } }
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = await makeClient(loop, url: url.mockProviderWebSocketURL())
        let (events, _) = await client.start()
        defer { Task { await client.shutdown() } }
        for await event in events { if case .connected = event { break } }
        await loop.setCoordinatorClientForTesting(client)

        await loop.startOOMContainment(
            markerURL: root.appendingPathComponent("oom-marker"),
            lastScanURL: root.appendingPathComponent("last-scan"), diagnosticReportsDirs: [],
            journalURL: root.appendingPathComponent("journal.json"))
        let monitor = try #require(await loop.memoryPressureMonitor)
        defer { monitor.cancel() }
        #expect(await loop.state.memoryProtectionRefuses != nil)
        monitor.handle(.critical)
        let told = try await mock.waitForSnapshot(timeout: .seconds(5)) {
            $0.heartbeats.contains { $0.status == .draining }
        }
        #expect(told != nil)
        #expect(await refuses(loop))
        // The sampler moves on to recovering within two seconds; that is still
        // the same refusal and sends nothing.
        try await Task.sleep(for: .seconds(2.5))
        let later = try await mock.waitForSnapshot(timeout: .seconds(1)) { _ in true }
        #expect(later?.heartbeats.filter { $0.status == .draining }.count == 1)
        #expect(await refuses(loop))
    }

    /// The coordinator ends an add-on hold at a draining heartbeat without
    /// `busy_reason: addon`. Memory refusals keep the reason of a hold or an
    /// owner pause that is on, and give none of their own.
    @Test func aBusyReasonStaysWhileMemoryIsRefused() async throws {
        let mock = MockCoordinator()
        let url = try await mock.start()
        defer { Task { await mock.shutdown() } }
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = await makeClient(loop, url: url.mockProviderWebSocketURL())
        let (events, _) = await client.start()
        defer { Task { await client.shutdown() } }
        for await event in events { if case .connected = event { break } }
        await loop.setCoordinatorClientForTesting(client)
        await loop.enableMeFirst(idle: .seconds(60))
        let addon = AddonHoldLoopTests.addon
        let peer = AddonPeer(identifier: addon)
        await loop.useAddonHoldForTesting(paths: nil, clock: AddonTestClock(1_000_000))
        await loop.setAddonTestOutbound(SendHandle { _ in })
        // Accepted work keeps the hold draining, so it never reaches its unload here.
        await loop.acceptAddonTestRequest("accepted")

        /// Every draining heartbeat so far, by reason, without repeats in a row.
        func reasons(until count: Int) async throws -> [ProviderBusyReason?] {
            @Sendable func distinct(_ heartbeats: [ProviderMessage.Heartbeat]) -> [ProviderBusyReason?] {
                heartbeats.filter { $0.status == .draining }.map { $0.busy?.reason }
                    .reduce(into: []) { if $0.last != .some($1) { $0.append($1) } }
            }
            let seen = try await mock.waitForSnapshot(timeout: .seconds(5)) { distinct($0.heartbeats).count >= count }
            return distinct(try #require(seen).heartbeats)
        }

        guard case .hold(let holdID, _, _, _) = await loop.handleAddonIPC(
            .hold(addon: addon, vmBytes: 1 << 30, leaseSeconds: 60), peer: peer) else {
            Issue.record("the hold was refused")
            return
        }
        #expect(try await reasons(until: 1) == [.addon])

        await loop.startOOMContainment(
            markerURL: root.appendingPathComponent("oom-marker"),
            lastScanURL: root.appendingPathComponent("last-scan"), diagnosticReportsDirs: [],
            journalURL: root.appendingPathComponent("journal.json"))
        let monitor = try #require(await loop.memoryPressureMonitor)
        defer { monitor.cancel() }
        let before = try #require(try await mock.waitForSnapshot(timeout: .seconds(1)) { _ in true }).heartbeats.count
        monitor.handle(.critical)
        let told = try await mock.waitForSnapshot(timeout: .seconds(5)) { $0.heartbeats.count > before }
        #expect(told?.heartbeats.last?.status == .draining)
        #expect(told?.heartbeats.last?.busy?.addon == addon)
        #expect(await refuses(loop))

        // The hold really ends while memory is still refused: no reason left.
        #expect(await loop.handleAddonIPC(.release(holdID: holdID), peer: peer) == .released)
        #expect(try await reasons(until: 2) == [.addon, nil])
        // The owner comes back to the Mac during the same refusal.
        await loop.noteLocalUse(.start)
        #expect(try await reasons(until: 3) == [.addon, nil, .owner])
        #expect(await refuses(loop))
        await loop.noteLocalUse(.end)
        await loop.finishAddonTestRequest("accepted")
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

    /// An accepted request parked inside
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

    /// On a live coordinator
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
