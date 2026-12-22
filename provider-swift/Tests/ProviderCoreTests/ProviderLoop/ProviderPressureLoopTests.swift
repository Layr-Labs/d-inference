import Foundation
import Testing

@testable import ProviderCore

@Suite("Provider pressure signals and predictive shedding")
struct ProviderPressureLoopTests {
    private static let hardware = HardwareInfo(
        machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
        memoryGb: 64, memoryAvailableGb: 60,
        cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40, memoryBandwidthGbs: 546)

    private func makeLoop(enabled: Bool) async throws -> (ProviderLoop, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pressure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: Self.hardware,
            models: [],
            config: ProviderConfig(
                provider: ProviderSettings(name: "pressure-test", pressureSignals: enabled),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)))
        let loop = try ProviderLoop(config: config, attestationSigner: nil)
        await loop.setDaemonStateFileForTesting(root.appendingPathComponent("daemon-state.json"))
        return (loop, root)
    }

    private func inputs(
        thermal: ProviderThermalState = .nominal,
        memory: ProviderMemoryPressure = .normal,
        queueDepth: Int = 0,
        queueLimit: Int = 64,
        inflight: Int = 0,
        concurrency: Int = 4,
        nowMs: Int64 = 1_800_000_000_000
    ) -> ProviderPressurePolicy.Inputs {
        ProviderPressurePolicy.Inputs(
            thermal: thermal, memoryPressure: memory,
            queueDepth: queueDepth, queueLimit: queueLimit,
            inflight: inflight, effectiveConcurrency: concurrency, nowMs: nowMs)
    }

    @Test func featureResolverDefaultsOffAndHonoursConfigAndEnvironment() {
        let off = ProviderConfig(provider: ProviderSettings(name: "p"))
        let on = ProviderConfig(provider: ProviderSettings(name: "p", pressureSignals: true))
        #expect(!off.provider.pressureSignals)
        #expect(!ProviderPressureSignals.isEnabled(config: off, environment: [:]))
        #expect(ProviderPressureSignals.isEnabled(config: on, environment: [:]))
        #expect(ProviderPressureSignals.isEnabled(config: off, environment: [
            ProviderPressureSignals.environmentKey: "1",
        ]))
        #expect(!ProviderPressureSignals.isEnabled(config: on, environment: [
            ProviderPressureSignals.environmentKey: "0",
        ]))
        #expect(!ProviderPressureSignals.isEnabled(config: on, environment: [
            ProviderPressureSignals.alternateEnvironmentKey: "off",
        ]))
        #expect(ProviderPressureSignals.isEnabled(config: off, environment: [
            ProviderPressureSignals.alternateEnvironmentKey: " TRUE ",
        ]))
        #expect(ProviderPressureSignals.isEnabled(config: on, environment: [
            ProviderPressureSignals.environmentKey: "maybe",
        ]))
        #expect(!ProviderPressureSignals.isEnabled(config: off, environment: [
            ProviderPressureSignals.environmentKey: "maybe",
        ]))
    }

    @Test func policyMapsThermalMemoryAndQueueConservatively() {
        #expect(ProviderPressurePolicy.evaluate(inputs()).state == .nominal)
        #expect(ProviderPressurePolicy.evaluate(inputs(thermal: .fair)).state == .nominal)

        let serious = ProviderPressurePolicy.evaluate(inputs(thermal: .serious))
        #expect(serious.state == .elevated)
        #expect(serious.acceptingNewWork == true)
        #expect(serious.shedFraction == 0)

        let warning = ProviderPressurePolicy.evaluate(inputs(memory: .warning))
        #expect(warning.state == .elevated)
        #expect(warning.acceptingNewWork == true)

        let thermalCritical = ProviderPressurePolicy.evaluate(inputs(thermal: .critical))
        #expect(thermalCritical.state == .shedding)
        #expect(thermalCritical.drainReason == .thermal)
        #expect(thermalCritical.acceptingNewWork == false)
        #expect(thermalCritical.admitAfterMs == ProviderPressurePolicy.shedAdmitAfterMs)
        #expect(thermalCritical.shedFraction == 1)

        let memoryCritical = ProviderPressurePolicy.evaluate(inputs(memory: .critical))
        #expect(memoryCritical.state == .shedding)
        #expect(memoryCritical.drainReason == .memory)

        let nearLimit = ProviderPressurePolicy.evaluate(inputs(queueDepth: 48, queueLimit: 64))
        #expect(nearLimit.state == .shedding)
        #expect(nearLimit.drainReason == .overload)

        let belowLimit = ProviderPressurePolicy.evaluate(inputs(queueDepth: 47, queueLimit: 64))
        #expect(belowLimit.state == .elevated)
        #expect(belowLimit.acceptingNewWork == true)

        let overConcurrency = ProviderPressurePolicy.evaluate(inputs(inflight: 5, concurrency: 4))
        #expect(overConcurrency.state == .shedding)

        let draining = ProviderPressurePolicy.evaluate(ProviderPressurePolicy.Inputs(
            draining: true, drainReason: .update, drainDeadlineMs: 42, nowMs: 7))
        #expect(draining.state == .draining)
        #expect(draining.drainReason == .update)
        #expect(draining.acceptingNewWork == false)
        #expect(draining.drainDeadlineMs == 42)
        #expect(draining.observedAtMs == 7)
    }

    @Test func prometheusRendererUsesLowCardinalityClosedLabels() {
        #expect(PressurePrometheusRenderer.render(nil).isEmpty)
        let sample = PressureMetricsSample(
            pressure: ProviderPressureSignal(state: .shedding, acceptingNewWork: false), shedRefusals: 3)
        let body = PressurePrometheusRenderer.render(sample)
        #expect(body.contains("# TYPE provider_pressure_state gauge"))
        #expect(body.contains("provider_pressure_state{state=\"shedding\"} 1"))
        #expect(body.contains("provider_pressure_accepting_new_work 0"))
        #expect(body.contains("provider_pressure_shed_refusals_total 3"))
        #expect(!body.contains("model="))
    }

    @Test func loopIsInertWithTheSwitchOff() async throws {
        let (loop, root) = try await makeLoop(enabled: false)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setPressureInputsForTesting { self.inputs(thermal: .critical) }
        #expect(await loop.refreshPressureSignal(announce: false) == nil)
        #expect(await loop.pressureSignalForTesting() == nil)
        #expect(await loop.pressureSheddingDecision() == nil)
        #expect(await loop.state.pressureProtocol == nil)
        let state = await loop.currentDaemonState()
        #expect(state.pressure == nil && state.pressureShedRefusals == nil)
    }

    @Test func loopPublishesSignalAndTransitions() async throws {
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setPressureInputsForTesting { self.inputs() }
        await loop.configurePressureSignals()
        #expect(await loop.state.pressureProtocol == 1)
        let nominal = try #require(await loop.pressureSignalForTesting())
        #expect(nominal.state == .nominal && nominal.seq == 1)
        #expect(nominal.thermal == .nominal && nominal.memoryPressure == .normal)

        await loop.setPressureInputsForTesting { self.inputs(thermal: .serious, memory: .warning) }
        let elevated = try #require(await loop.refreshPressureSignal(announce: false))
        #expect(elevated.state == .elevated)
        #expect(elevated.thermal == .serious && elevated.memoryPressure == .warning)
        #expect(elevated.seq == 2)

        await loop.setPressureInputsForTesting { self.inputs(thermal: .critical) }
        let shedding = try #require(await loop.pressureSheddingDecision())
        #expect(shedding.state == .shedding && shedding.drainReason == .thermal)
        #expect(ProviderLoop.pressureTransitionIsMaterial(previous: elevated, current: shedding))

        await loop.setPressureInputsForTesting { self.inputs(memory: .critical) }
        let memory = try #require(await loop.refreshPressureSignal(announce: false))
        #expect(memory.state == .shedding && memory.drainReason == .memory)
        #expect(memory.memoryPressure == .critical)
    }

    @Test func drainSignallingPublishesReasonDeadlineThenClears() async throws {
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setPressureInputsForTesting { self.inputs() }
        await loop.beginServingDrain(owner: .update, deadlineMs: 1_800_000_123_000)
        let draining = try #require(await loop.pressureSignalForTesting())
        #expect(draining.state == .draining)
        #expect(draining.drainReason == .update)
        #expect(draining.acceptingNewWork == false)
        #expect(draining.drainDeadlineMs == 1_800_000_123_000)
        #expect(await loop.pressureSheddingDecision() == nil)

        await loop.clearPressureDrainState()
        let resumed = try #require(await loop.pressureSignalForTesting())
        #expect(resumed.state == .nominal && resumed.acceptingNewWork == true)
        #expect(resumed.drainDeadlineMs == nil)
    }

    @Test func sheddingGateRefusesNewWorkWithoutTouchingActiveRequests() async throws {
        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            private var messages: [OutboundMessage] = []
            func append(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
            var all: [OutboundMessage] { lock.withLock { messages } }
        }

        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setPressureInputsForTesting { self.inputs(thermal: .critical) }
        await loop.holdActiveRequestForPressureTest("active-request")
        let capture = Capture()
        let send = SendHandle { capture.append($0) }
        let rejected = await loop.rejectIfPressureShedding(
            requestId: "req-shed", send: send,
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
        #expect(failure.retryAfterMs == ProviderPressurePolicy.shedAdmitAfterMs)
        #expect(failure.shedReason == .thermal)
        #expect(await loop.acceptedLifecycleRequests.contains("active-request"))
        #expect(await loop.lifecycleRemaining == 1)
        #expect(await loop.pressureShedRefusals == 1)
        let state = await loop.currentDaemonState()
        #expect(state.pressureShedRefusals == 1)

        // Off-switch: the gate is a no-op and sends nothing.
        let (off, root2) = try await makeLoop(enabled: false)
        defer { try? FileManager.default.removeItem(at: root2) }
        await off.setPressureInputsForTesting { self.inputs(thermal: .critical) }
        let offCapture = Capture()
        let offRejected = await off.rejectIfPressureShedding(
            requestId: "req-off", send: SendHandle { offCapture.append($0) },
            lookupReceiptFinalizer: PrefixCacheLookupReceiptFinalizer(callback: nil))
        #expect(!offRejected)
        #expect(offCapture.all.isEmpty)
    }

    @Test func kernelProbeClearsRecoveredCriticalLevelWithPressureSignalsOff() async throws {
        let (loop, root) = try await makeLoop(enabled: false)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setKernelMemoryPressureProbeForTesting { .critical }
        #expect(await loop.refreshMemoryPressureLevel() == .critical)
        #expect(loop.lastMemoryPressureLevel.value == .critical)

        await loop.setKernelMemoryPressureProbeForTesting { .normal }
        #expect(await loop.refreshMemoryPressureLevel() == .normal)
        #expect(loop.lastMemoryPressureLevel.value == .normal)

        await loop.setKernelMemoryPressureProbeForTesting { nil }
        #expect(await loop.refreshMemoryPressureLevel() == .normal)
    }

    @Test func daemonStateRoundTripsPressureThroughSnakeCaseCoder() async throws {
        let (loop, root) = try await makeLoop(enabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await loop.setPressureInputsForTesting {
            self.inputs(thermal: .serious, memory: .warning, queueDepth: 3,
                        inflight: 2, concurrency: 4)
        }
        let signal = try #require(await loop.refreshPressureSignal(announce: false))
        let snapshot = await loop.currentDaemonState()
        #expect(snapshot.pressure == signal)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try encoder.encode(snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pressure = try #require(object["pressure"] as? [String: Any])
        #expect(pressure["memory_pressure"] as? String == "warning")
        #expect(pressure["drain_reason"] == nil)
        let decoded = try decoder.decode(DaemonState.self, from: data)
        #expect(decoded.pressure == signal)
        #expect(decoded.pressure?.thermal == .serious)
        #expect(decoded.pressure?.memoryPressure == .warning)
        #expect(decoded.pressure?.queueDepth == 3)
    }
}

private extension ProviderLoop {
    func holdActiveRequestForPressureTest(_ id: String) {
        acceptedLifecycleRequests.insert(id)
    }
}
