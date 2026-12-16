/// Provider pressure/drain signals, the default-off beta switch, the loop's
/// shedding gate, drain notices, low-cardinality local metrics, daemon-state
/// persistence and event heartbeats. No model is loaded and no GPU is touched.
import Foundation
import Testing
@testable import ProviderCore

// MARK: - Fixtures

private func pressureTestHardware() -> HardwareInfo {
    HardwareInfo(
        machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
        memoryGb: 128, memoryAvailableGb: 124,
        cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40, memoryBandwidthGbs: 546
    )
}

private func pressureConfig(enabled: Bool) -> ProviderConfig {
    ProviderConfig(
        provider: ProviderSettings(name: "pressure-test", memoryReserveGB: 1, pressureSignals: enabled),
        backend: BackendSettings(idleTimeoutMins: 0),
        coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)
    )
}

private func makePressureLoop(enabled: Bool) throws -> ProviderLoop {
    let config = ProviderLoopConfig(
        coordinatorURL: "ws://127.0.0.1:0/ignored",
        hardware: pressureTestHardware(),
        models: [],
        config: pressureConfig(enabled: enabled)
    )
    return try ProviderLoop(
        config: config, attestationSigner: nil,
        kvBudgetForTesting: ScriptedProviderMemory.budget())
}

private final class PressureOutboundCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [OutboundMessage] = []
    func append(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
    var all: [OutboundMessage] { lock.withLock { messages } }
}

private func pressureJSON(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private extension ProviderLoop {
    /// A coordinator request that only cancellation ends, for proving the
    /// shedding gate never cancels accepted work.
    func startPressureTestRequest(_ id: String) {
        acceptedLifecycleRequests.insert(id)
        inflightTasks[id] = Task {
            try? await Task.sleep(for: .seconds(3_600))
            self.acceptedLifecycleRequests.remove(id)
        }
    }
    func pressureTestRequestTask(_ id: String) -> Task<Void, Never>? { inflightTasks[id] }
    func finishPressureTestRequest(_ id: String) {
        inflightTasks[id]?.cancel()
        inflightTasks[id] = nil
        acceptedLifecycleRequests.remove(id)
    }
}

@Suite("Provider pressure signals")
struct PressureSignalsTests {

    // MARK: - Feature resolver

    @Test("pressure signals default off in config and resolve env overrides for both names")
    func resolverGrammarAndPrecedence() {
        let off = pressureConfig(enabled: false)
        let on = pressureConfig(enabled: true)

        #expect(ProviderPressureSignals.betaFeatureID == "pressure-signals")
        #expect(ProviderPressureSignals.isEnabled(config: off, environment: [:]) == false)
        #expect(ProviderPressureSignals.isEnabled(config: on, environment: [:]) == true)

        for value in ["1", "true", " TRUE ", "on", "yes", "\nOn\t"] {
            #expect(ProviderPressureSignals.isEnabled(config: off, environment: [
                ProviderPressureSignals.environmentKey: value
            ]) == true)
            #expect(ProviderPressureSignals.isEnabled(config: off, environment: [
                ProviderPressureSignals.alternateEnvironmentKey: value
            ]) == true)
        }
        for value in ["0", "false", "FALSE ", "off", "no", "  Off"] {
            #expect(ProviderPressureSignals.isEnabled(config: on, environment: [
                ProviderPressureSignals.environmentKey: value
            ]) == false)
            #expect(ProviderPressureSignals.isEnabled(config: on, environment: [
                ProviderPressureSignals.alternateEnvironmentKey: value
            ]) == false)
        }
        // Unknown and empty values defer to config.
        for value in ["", "   ", "maybe", "2", "enabled"] {
            #expect(ProviderPressureSignals.isEnabled(config: on, environment: [
                ProviderPressureSignals.environmentKey: value
            ]) == true)
            #expect(ProviderPressureSignals.isEnabled(config: off, environment: [
                ProviderPressureSignals.alternateEnvironmentKey: value
            ]) == false)
        }
        // Primary name wins over alias; first explicit value wins.
        #expect(ProviderPressureSignals.isEnabled(config: on, environment: [
            ProviderPressureSignals.environmentKey: "0",
            ProviderPressureSignals.alternateEnvironmentKey: "1"
        ]) == false)
        #expect(ProviderPressureSignals.isEnabled(config: off, environment: [
            ProviderPressureSignals.environmentKey: "1",
            ProviderPressureSignals.alternateEnvironmentKey: "0"
        ]) == true)
    }

    @Test("launchagent forwards both pressure override names")
    func launchAgentPassthroughContainsBothKeys() {
        let primary = ProviderPressureSignals.environmentKey
        let alias = ProviderPressureSignals.alternateEnvironmentKey
        #expect(primary == "DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL")
        #expect(alias == "DARKBLOOM_PROVIDER_PRESSURE_SIGNALS")
        #expect(LaunchAgent.passthroughEnvKeys.contains(primary))
        #expect(LaunchAgent.passthroughEnvKeys.contains(alias))
        let forwarded = LaunchAgent.passthroughEnvironment(
            from: [primary: "1", alias: "0"], injected: [])
        #expect(forwarded[primary] == "1")
        #expect(forwarded[alias] == "0")
    }

    // MARK: - Pure policy and clamps

    @Test("policy maps thermal, memory, queue and draining pressure states")
    func policyMapping() {
        let nominal = ProviderPressurePolicy.evaluate(.init(thermal: .nominal, nowMs: 10))
        #expect(nominal.state == .nominal)
        #expect(nominal.drainReason == nil)
        #expect(nominal.acceptingNewWork == true)
        #expect(nominal.admitAfterMs == nil)
        #expect(nominal.shedFraction == 0)
        #expect(nominal.observedAtMs == 10)

        #expect(ProviderPressurePolicy.evaluate(.init(thermal: .fair, nowMs: 1)).state == .nominal)
        for inputs in [
            ProviderPressurePolicy.Inputs(thermal: .serious, nowMs: 2),
            ProviderPressurePolicy.Inputs(memoryPressure: .warning, nowMs: 3),
            ProviderPressurePolicy.Inputs(queueDepth: 1, queueLimit: 10_000, nowMs: 4),
            ProviderPressurePolicy.Inputs(queueDepth: 100, queueLimit: 200, nowMs: 5),
        ] {
            let signal = ProviderPressurePolicy.evaluate(inputs)
            #expect(signal.state == .elevated)
            #expect(signal.drainReason == nil)
            #expect(signal.acceptingNewWork == true)
            #expect(signal.admitAfterMs == 0)
            #expect(signal.shedFraction == 0)
        }

        let thermalCritical = ProviderPressurePolicy.evaluate(.init(thermal: .critical, nowMs: 6))
        #expect(thermalCritical.state == .shedding)
        #expect(thermalCritical.drainReason == .thermal)
        #expect(thermalCritical.acceptingNewWork == false)
        #expect(thermalCritical.admitAfterMs == ProviderPressurePolicy.shedAdmitAfterMs)
        #expect(thermalCritical.shedFraction == 1)

        let memoryCritical = ProviderPressurePolicy.evaluate(.init(memoryPressure: .critical, nowMs: 7))
        #expect(memoryCritical.state == .shedding)
        #expect(memoryCritical.drainReason == .memory)
        #expect(memoryCritical.acceptingNewWork == false)

        let queueOverload = ProviderPressurePolicy.evaluate(.init(
            queueDepth: 75, queueLimit: 100, inflight: 2, effectiveConcurrency: 2, nowMs: 8))
        #expect(queueOverload.state == .shedding)
        #expect(queueOverload.drainReason == .overload)
        #expect(queueOverload.acceptingNewWork == false)

        // Below 75% of the queue limit with no queue depth is nominal.
        let queueBelow = ProviderPressurePolicy.evaluate(.init(
            queueDepth: 74, queueLimit: 100, inflight: 1, effectiveConcurrency: 4, nowMs: 9))
        #expect(queueBelow.state == .elevated)

        // Precedence: thermal > memory > queue while shedding.
        let all = ProviderPressurePolicy.evaluate(.init(
            thermal: .critical, memoryPressure: .critical, queueDepth: 100, queueLimit: 100))
        #expect(all.drainReason == .thermal)
        let memoryOverQueue = ProviderPressurePolicy.evaluate(.init(
            memoryPressure: .critical, queueDepth: 100, queueLimit: 100))
        #expect(memoryOverQueue.drainReason == .memory)

        let draining = ProviderPressurePolicy.evaluate(.init(
            thermal: .critical, memoryPressure: .critical, draining: true,
            drainReason: .lifecycle, drainDeadlineMs: 123_456, nowMs: 11))
        #expect(draining.state == .draining)
        #expect(draining.drainReason == .lifecycle)
        #expect(draining.acceptingNewWork == false)
        #expect(draining.admitAfterMs == ProviderPressurePolicy.shedAdmitAfterMs)
        #expect(draining.shedFraction == 1)
        #expect(draining.drainDeadlineMs == 123_456)

        let drainingUnknown = ProviderPressurePolicy.evaluate(.init(draining: true, nowMs: 12))
        #expect(drainingUnknown.state == .draining)
        #expect(drainingUnknown.drainReason == .unknown)
        #expect(drainingUnknown.drainDeadlineMs == nil)
    }

    @Test("policy queue helpers treat inflated queue or over-concurrency as overload")
    func policyQueueHelpers() {
        #expect(ProviderPressurePolicy.isQueueOverloaded(.init(queueDepth: 0, queueLimit: 100)) == false)
        #expect(ProviderPressurePolicy.isQueueOverloaded(.init(queueDepth: 74, queueLimit: 100)) == false)
        #expect(ProviderPressurePolicy.isQueueOverloaded(.init(queueDepth: 75, queueLimit: 100)) == true)
        #expect(ProviderPressurePolicy.isQueueOverloaded(.init(queueLimit: 0)) == false)
        #expect(ProviderPressurePolicy.isQueueOverloaded(.init(inflight: 3, effectiveConcurrency: 2)) == true)
        #expect(ProviderPressurePolicy.isQueueOverloaded(.init(inflight: 2, effectiveConcurrency: 2)) == false)
        #expect(ProviderPressurePolicy.isQueueElevated(.init(queueDepth: 1)) == true)
        #expect(ProviderPressurePolicy.isQueueElevated(.init(queueDepth: 0)) == false)
        #expect(ProviderPressurePolicy.isQueueElevated(.init(inflight: 2, effectiveConcurrency: 2)) == true)
        #expect(ProviderPressurePolicy.isQueueElevated(.init(inflight: 1, effectiveConcurrency: 2)) == false)
    }

    @Test("pressure signal clamps timings, fractions and counts")
    func signalClampsAndDefaults() {
        #expect(ProviderPressureSignal().state == .nominal)
        #expect(ProviderPressureSignal.protocolVersion == 1)
        #expect(ProviderPressureSignal.maxAdmitAfterMs == 600_000)

        #expect(ProviderPressureSignal(state: .shedding, admitAfterMs: -50).admitAfterMs == 0)
        #expect(ProviderPressureSignal(state: .shedding, admitAfterMs: 600_000).admitAfterMs == 600_000)
        #expect(ProviderPressureSignal(state: .shedding, admitAfterMs: 999_999).admitAfterMs == 600_000)
        #expect(ProviderPressureSignal(state: .shedding, shedFraction: -0.5).shedFraction == 0)
        #expect(ProviderPressureSignal(state: .shedding, shedFraction: 0.25).shedFraction == 0.25)
        #expect(ProviderPressureSignal(state: .shedding, shedFraction: 1.5).shedFraction == 1)
        #expect(ProviderPressureSignal(state: .shedding, shedFraction: .nan).shedFraction == 0)
        #expect(ProviderPressureSignal(state: .shedding, shedFraction: .infinity).shedFraction == 0)
        let negative = ProviderPressureSignal(
            state: .shedding, queueDepth: -3, queueLimit: -4, inflight: -5,
            effectiveConcurrency: -6, availableSlots: -7)
        #expect(negative.queueDepth == 0)
        #expect(negative.queueLimit == 0)
        #expect(negative.inflight == 0)
        #expect(negative.effectiveConcurrency == 0)
        #expect(negative.availableSlots == 0)
    }

    @Test("transition materiality fires only on state, thermal, memory, drain or accepting changes")
    func transitionMateriality() {
        let base = ProviderPressureSignal(
            state: .nominal, thermal: .nominal, memoryPressure: .normal,
            acceptingNewWork: true, observedAtMs: 10)
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: nil, current: base))
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: base) == false)
        var laterSample = base
        laterSample.observedAtMs = 20
        laterSample.seq = 99
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: laterSample) == false)

        var hot = base
        hot.thermal = .serious
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: hot))
        var warned = base
        warned.memoryPressure = .warning
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: warned))
        var shed = base
        shed.state = .shedding
        shed.acceptingNewWork = false
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: shed))
        var drain = base
        drain.state = .draining
        drain.drainReason = .addon
        drain.drainDeadlineMs = 77
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: drain))
        var reasonOnly = drain
        reasonOnly.drainReason = .update
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: drain, current: reasonOnly))
        var deadlineOnly = drain
        deadlineOnly.drainDeadlineMs = 88
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: drain, current: deadlineOnly))
        var acceptingOnly = base
        acceptingOnly.acceptingNewWork = false
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: base, current: acceptingOnly))
    }

    // MARK: - Loop switch off preserves the parent

    @Test("switch off preserves the parent loop, heartbeat bytes, metrics and admission")
    func disabledLoopPreservesParentBehavior() async throws {
        let loop = try makePressureLoop(enabled: false)
        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .critical, memoryPressure: .critical, nowMs: 5)
        }

        #expect(await loop.refreshPressureSignal(announce: false) == nil)
        #expect(await loop.pressureSignalForTesting() == nil)
        let state = await loop.state
        #expect(state.pressure == nil)
        #expect(state.pressureProtocol == nil)
        #expect(state.pressureShedRefusals == 0)
        #expect(await loop.pressureSheddingDecision() == nil)
        #expect(await loop.pressureMetricsSampleForLocal() == nil)

        let client = CoordinatorClient(
            config: CoordinatorClientConfig(
                url: "ws://127.0.0.1:0/ignored", hardware: pressureTestHardware(),
                models: [], backendName: "mlx-swift", heartbeatInterval: 60, publicKey: "cHVibGlj"),
            stats: AtomicProviderStats(), state: state, liveAPNsToken: { nil })
        let heartbeat = try pressureJSON(Data(try #require(await client.buildHeartbeatJSON()).utf8))
        #expect(heartbeat["pressure"] == nil)
        #expect(heartbeat["pressure_protocol"] == nil)

        let captured = PressureOutboundCapture()
        let rejected = await loop.rejectIfPressureShedding(
            requestId: "req-off", send: SendHandle { captured.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(rejected == false)
        #expect(captured.all.isEmpty)
        #expect(await loop.currentDaemonState().pressure == nil)
        #expect(await loop.currentDaemonState().pressureShedRefusals == nil)

        // Existing drain behavior is untouched when the feature is off.
        await loop.beginServingDrain(owner: .lifecycle, deadlineMs: 42)
        #expect(await loop.state.refusingNewWork)
        #expect(await loop.pressureSignalForTesting() == nil)
        let tracker = await loop.localResponseTracker
        var refused = false
        do { _ = try tracker.admit() } catch { refused = true }
        #expect(refused)
        #expect(await loop.currentDaemonState().pressure == nil)
    }

    // MARK: - Loop sampling, shedding gate and active work

    @Test("enabled loop publishes snapshots, sheds only new work and never cancels active work")
    func enabledLoopSheddingGateAndMetrics() async throws {
        let loop = try makePressureLoop(enabled: true)
        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .nominal, memoryPressure: .normal, nowMs: 100)
        }
        let nominal = try #require(await loop.refreshPressureSignal(announce: false))
        #expect(nominal.state == .nominal)
        #expect(nominal.seq == 1)
        let state = await loop.state
        #expect(state.pressureProtocol == 1)
        #expect(state.pressure == nominal)
        #expect(state.pressureShedRefusals == 0)

        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .serious, nowMs: 200)
        }
        let elevated = try #require(await loop.refreshPressureSignal(announce: false))
        #expect(elevated.state == .elevated)
        #expect(elevated.admitAfterMs == 0)
        #expect(elevated.seq == 2)
        #expect(await loop.pressureSheddingDecision() == nil)

        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(
                thermal: .critical, queueDepth: 10, queueLimit: 100,
                inflight: 1, effectiveConcurrency: 2, nowMs: 300)
        }
        let shedding = try #require(await loop.refreshPressureSignal(announce: false))
        #expect(shedding.state == .shedding)
        #expect(shedding.drainReason == .thermal)
        #expect(shedding.acceptingNewWork == false)
        #expect(shedding.admitAfterMs == 1_500)
        #expect(await loop.pressureSheddingDecision()?.drainReason == .thermal)

        // An accepted request and a local response lease stay intact while a
        // new request is refused.
        await loop.startPressureTestRequest("req-active")
        let activeTask = try #require(await loop.pressureTestRequestTask("req-active"))
        let tracker = await loop.localResponseTracker
        let lease = try tracker.admit()
        defer { lease.release(); activeTask.cancel() }

        let captured = PressureOutboundCapture()
        let rejected = await loop.rejectIfPressureShedding(
            requestId: "req-shed", send: SendHandle { captured.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(rejected)
        #expect(activeTask.isCancelled == false)
        #expect(await loop.pressureTestRequestTask("req-active") != nil)
        #expect(tracker.activeCount == 1)
        #expect(await loop.state.pressureShedRefusals == 1)
        #expect(await loop.currentDaemonState().pressureShedRefusals == 1)

        let message = try #require(captured.all.first)
        let frame = try pressureJSON(try CoordinatorClientCodec.encodeOutboundMessage(message))
        #expect(frame["type"] as? String == "inference_error")
        #expect(frame["request_id"] as? String == "req-shed")
        #expect(frame["status_code"] as? Int == 503)
        #expect(frame["error_reason"] as? String == "draining")
        #expect(frame["rejection_reason"] as? String == "slot_state")
        #expect(frame["retry_after_ms"] as? Int == 1_500)
        #expect(frame["shed_reason"] as? String == "thermal")
        #expect(frame["feasible_after_ms"] as? Int == 1_500)

        let latest = try #require(await loop.pressureSignalForTesting())
        #expect(latest.state == .shedding)
        #expect(latest.drainReason == .thermal)
        #expect(latest.seq == 4)
        let sample = try #require(await loop.pressureMetricsSampleForLocal())
        #expect(sample.pressure == latest)
        #expect(sample.shedRefusals == 1)
        let text = PressurePrometheusRenderer.render(sample)
        #expect(text.contains("provider_pressure_state{state=\"shedding\"} 1"))
        #expect(text.contains("provider_pressure_accepting_new_work 0"))
        #expect(text.contains("provider_pressure_shed_refusals_total 1"))

        await loop.finishPressureTestRequest("req-active")
        lease.release()
        #expect(tracker.activeCount == 0)
    }

    @Test("enabled heartbeat carries pressure protocol and snapshot")
    func enabledHeartbeatCarriesPressureFields() async throws {
        let loop = try makePressureLoop(enabled: true)
        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .serious, memoryPressure: .warning, nowMs: 50)
        }
        let signal = try #require(await loop.refreshPressureSignal(announce: false))
        let state = await loop.state

        let client = CoordinatorClient(
            config: CoordinatorClientConfig(
                url: "ws://127.0.0.1:0/ignored", hardware: pressureTestHardware(),
                models: [], backendName: "mlx-swift", heartbeatInterval: 60, publicKey: "cHVibGlj"),
            stats: AtomicProviderStats(), state: state, liveAPNsToken: { nil })
        let heartbeat = try pressureJSON(Data(try #require(await client.buildHeartbeatJSON()).utf8))
        #expect(heartbeat["pressure_protocol"] as? Int == 1)
        let pressure = try #require(heartbeat["pressure"] as? [String: Any])
        #expect(pressure["state"] as? String == "elevated")
        #expect(pressure["thermal"] as? String == "serious")
        #expect(pressure["memory_pressure"] as? String == "warning")
        #expect(pressure["accepting_new_work"] as? Bool == true)
        #expect(pressure["seq"] as? Int == signal.seq.map(Int.init))
    }

    // MARK: - Drain notices

    @Test("drain owners map onto pressure drain reasons and deadlines")
    func drainReasonsAndDeadlines() async throws {
        let cases: [(ProviderDrain.Owner, ProviderDrainReason)] = [
            (.lifecycle, .lifecycle),
            (.update, .update),
            (.reconnect, .update),
            (.modelSwitch, .update),
            (.addonHold, .addon),
        ]
        for (owner, expected) in cases {
            let loop = try makePressureLoop(enabled: true)
            await loop.setPressureInputsForTesting {
                ProviderPressurePolicy.Inputs(thermal: .nominal, memoryPressure: .normal, nowMs: 10)
            }
            await loop.beginServingDrain(owner: owner, deadlineMs: 1_800_000_000_123)
            let signal = try #require(await loop.pressureSignalForTesting())
            #expect(signal.state == .draining)
            #expect(signal.drainReason == expected)
            #expect(signal.acceptingNewWork == false)
            #expect(signal.drainDeadlineMs == 1_800_000_000_123)
            #expect(signal.admitAfterMs == ProviderPressurePolicy.shedAdmitAfterMs)
            #expect(await loop.state.refusingNewWork)
            #expect(await loop.servingDrain.refusing)
            let tracker = await loop.localResponseTracker
            var refused = false
            do { _ = try tracker.admit() } catch { refused = true }
            #expect(refused)
        }
    }

    @Test("resuming an add-on hold clears the pressure drain state")
    func addonHoldResumeClearsDrain() async throws {
        let loop = try makePressureLoop(enabled: true)
        await loop.beginServingDrain(owner: .addonHold, deadlineMs: 999)
        let draining = try #require(await loop.pressureSignalForTesting())
        #expect(draining.state == .draining)
        #expect(draining.drainReason == .addon)
        await loop.resumeAfterAddonHold()
        let resumed = try #require(await loop.pressureSignalForTesting())
        #expect(resumed.state == .nominal)
        #expect(resumed.acceptingNewWork == true)
        #expect(resumed.drainReason == nil)
        #expect(resumed.drainDeadlineMs == nil)
    }

    // MARK: - Metrics and daemon state

    @Test("local metrics use low-cardinality closed labels")
    func prometheusRendererIsLowCardinality() {
        #expect(PressurePrometheusRenderer.render(nil) == "")
        let nominal = PressurePrometheusRenderer.render(
            PressureMetricsSample(pressure: nil, shedRefusals: 0))
        #expect(nominal == """
        # TYPE provider_pressure_state gauge
        provider_pressure_state{state="nominal"} 1
        # TYPE provider_pressure_accepting_new_work gauge
        provider_pressure_accepting_new_work 1
        # TYPE provider_pressure_shed_refusals_total counter
        provider_pressure_shed_refusals_total 0

        """)

        let signal = ProviderPressureSignal(
            state: .shedding, drainReason: .thermal, admitAfterMs: 1500, shedFraction: 1,
            thermal: .critical, memoryPressure: .critical, acceptingNewWork: false,
            observedAtMs: 1, seq: 2)
        let rendered = PressurePrometheusRenderer.render(
            PressureMetricsSample(pressure: signal, shedRefusals: 3))
        let lines = rendered.split(separator: "\n").map(String.init)
        #expect(lines == [
            "# TYPE provider_pressure_state gauge",
            "provider_pressure_state{state=\"shedding\"} 1",
            "# TYPE provider_pressure_accepting_new_work gauge",
            "provider_pressure_accepting_new_work 0",
            "# TYPE provider_pressure_shed_refusals_total counter",
            "provider_pressure_shed_refusals_total 3",
        ])
        // Only the closed state enum is a label; no model/provider/drain values.
        #expect(rendered.contains("model=") == false)
        #expect(rendered.contains("provider=") == false)
        #expect(rendered.contains("thermal") == false)
        #expect(rendered.contains("drain_reason") == false)
    }

    @Test("daemon state round-trips pressure fields and omits them when absent")
    func daemonStatePersistence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pressure-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("daemon-state.json")

        let signal = ProviderPressureSignal(
            state: .shedding, drainReason: .thermal, admitAfterMs: 1500, shedFraction: 1,
            queueDepth: 3, queueLimit: 10, inflight: 2, effectiveConcurrency: 4,
            thermal: .critical, memoryPressure: .warning, acceptingNewWork: false,
            drainDeadlineMs: 1_800_000_000_000, availableSlots: 2,
            observedAtMs: 1_700_000_000_000, seq: 7)
        let state = DaemonState(
            pid: 123, version: "test", writtenAt: 1_000, startedAt: 900,
            pressure: signal, pressureShedRefusals: 2)
        DaemonStateFile.write(state, to: path)

        let decoded = try #require(DaemonStateFile.read(from: path))
        #expect(decoded.pressure == signal)
        #expect(decoded.pressureShedRefusals == 2)
        let json = try pressureJSON(try Data(contentsOf: path))
        #expect(json["pressure_shed_refusals"] as? Int == 2)
        let pressure = try #require(json["pressure"] as? [String: Any])
        #expect(pressure["state"] as? String == "shedding")
        #expect(pressure["drain_reason"] as? String == "thermal")
        #expect(pressure["memory_pressure"] as? String == "warning")
        #expect(pressure["accepting_new_work"] as? Bool == false)

        let legacy = DaemonState(pid: 124, version: "test", writtenAt: 2_000, startedAt: 1_900)
        DaemonStateFile.write(legacy, to: path)
        let legacyJSON = try pressureJSON(try Data(contentsOf: path))
        #expect(legacyJSON["pressure"] == nil)
        #expect(legacyJSON["pressure_shed_refusals"] == nil)
        let legacyDecoded = try #require(DaemonStateFile.read(from: path))
        #expect(legacyDecoded.pressure == nil)
        #expect(legacyDecoded.pressureShedRefusals == nil)
    }

    // MARK: - Drain barrier extras on wire

    @Test("update drain barrier carries drain_reason and deadline only when enabled")
    func updateDrainBarrierCarriesNoticeOnlyWhenEnabled() async throws {
        for enabled in [false, true] {
            let mock = MockCoordinator()
            let url = try await mock.start().mockProviderWebSocketURL()
            let loop = try makePressureLoop(enabled: enabled)
            let client = CoordinatorClient(
                config: CoordinatorClientConfig(
                    url: url, hardware: pressureTestHardware(), models: [],
                    backendName: "mlx-swift", heartbeatInterval: 3_600, publicKey: "cHVibGlj"),
                stats: AtomicProviderStats(), state: await loop.state, liveAPNsToken: { nil })
            let (events, _) = await client.start()
            defer {
                Task {
                    await client.shutdown()
                    await mock.shutdown()
                }
            }
            for await event in events { if case .connected = event { break } }
            await loop.setCoordinatorClientForTesting(client)
            let reader = Task {
                for await event in events {
                    if case .drainAck(let id) = event { await client.completeDrainAcknowledgement(id) }
                }
            }
            defer { reader.cancel() }

            await loop.beginUpdateDraining(deadlineMs: 1_800_000_000_000)
            #expect(await loop.waitForSafeDisconnect(timeout: .seconds(3), reason: "test"))
            let captured = try #require(try await mock.waitForSnapshot(timeout: .seconds(5)) {
                !$0.drainBarriers.isEmpty
            })
            #expect(captured.drainBarriers.count == 1)
            if enabled {
                let notice = try #require(captured.drainBarrierNotices.first)
                #expect(notice.drainReason == .update)
                #expect(notice.drainDeadlineMs == 1_800_000_000_000)
            } else {
                #expect(captured.drainBarrierNotices.isEmpty)
            }
        }
    }

    // MARK: - Event heartbeat on wire

    @Test("thermal and memory transitions emit event heartbeats through the mock coordinator")
    func eventHeartbeatOnTransition() async throws {
        let mock = MockCoordinator()
        let url = try await mock.start().mockProviderWebSocketURL()
        let loop = try makePressureLoop(enabled: true)
        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .nominal, memoryPressure: .normal, nowMs: 1)
        }
        _ = try #require(await loop.refreshPressureSignal(announce: false))

        let client = CoordinatorClient(
            config: CoordinatorClientConfig(
                url: url, hardware: pressureTestHardware(), models: [],
                backendName: "mlx-swift", heartbeatInterval: 3_600, publicKey: "cHVibGlj"),
            stats: AtomicProviderStats(), state: await loop.state, liveAPNsToken: { nil })
        defer {
            Task {
                await client.shutdown()
                await mock.shutdown()
            }
        }
        _ = await client.start()
        let register = try #require(try await mock.awaitFirstRegister(timeout: .seconds(10)))
        #expect(register.pressureProtocol == 1)
        #expect(register.pressure?.state == .nominal)
        await loop.setCoordinatorClientForTesting(client)

        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .serious, memoryPressure: .normal, nowMs: 2)
        }
        _ = try #require(await loop.refreshPressureSignal(announce: true))
        let heated = try #require(try await mock.waitForSnapshot(timeout: .seconds(5)) {
            $0.heartbeats.contains {
                $0.pressure?.state == .elevated && $0.pressure?.thermal == .serious
            }
        })
        let heatedBeat = try #require(heated.heartbeats.last {
            $0.pressure?.state == .elevated && $0.pressure?.thermal == .serious
        })
        #expect(heatedBeat.pressureProtocol == 1)

        await loop.setPressureInputsForTesting {
            ProviderPressurePolicy.Inputs(thermal: .nominal, memoryPressure: .critical, nowMs: 3)
        }
        _ = try #require(await loop.refreshPressureSignal(announce: true))
        let shed = try #require(try await mock.waitForSnapshot(timeout: .seconds(5)) {
            $0.heartbeats.contains {
                $0.pressure?.state == .shedding && $0.pressure?.memoryPressure == .critical
            }
        })
        let shedBeat = try #require(shed.heartbeats.last {
            $0.pressure?.state == .shedding && $0.pressure?.memoryPressure == .critical
        })
        #expect(shedBeat.pressure?.drainReason == .memory)
        #expect(shedBeat.pressure?.acceptingNewWork == false)
        #expect(shedBeat.pressure?.seq != heatedBeat.pressure?.seq)
    }
}
