// Copyright © 2026 Eigen Labs.
// Unit tests for v28 instant idle wake, 0 ms busy->idle reporting, prompt
// cancellation, native retirement notification, coalesced runtime capacity
// reads, and warm-direct WorkFIFO admission (no model weights, no GPU evals).

import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

@Suite("v28 Idle Residency, Instant Reporting, Cancel & WorkFIFO", .serialized)
struct V28IdleReportingTests {

    // MARK: - 1. Universal Idle Metal Residency Heartbeat

    @Test("DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT defaults to 1000 ms and honors off kill-switches")
    func idleResidencyHeartbeatSwitchParsing() {
        let key = IdleResidencyHeartbeat.environmentKey
        #expect(key == "DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT")
        #expect(IdleResidencyHeartbeat.isEnabled(environment: [:]))
        #expect(IdleResidencyHeartbeat.heartbeatInterval(environment: [:]) == .milliseconds(1000))
        for enabled in ["", "1", "on", "true", "yes", " 1 "] {
            #expect(IdleResidencyHeartbeat.isEnabled(environment: [key: enabled]), "\(enabled.debugDescription)")
            #expect(IdleResidencyHeartbeat.heartbeatInterval(environment: [key: enabled]) == .milliseconds(1000))
        }
        for disabled in ["0", " 0 ", "off", "OFF", "false", "False", "no", " NO\n"] {
            #expect(!IdleResidencyHeartbeat.isEnabled(environment: [key: disabled]), "\(disabled.debugDescription)")
            #expect(IdleResidencyHeartbeat.heartbeatInterval(environment: [key: disabled]) == nil)
        }
    }

    @Test("adoptIdleResidencyHeartbeat enables EngineV2 idle heartbeat and shutdown stops it cleanly")
    func adoptAndStopIdleResidencyHeartbeat() async {
        let kinds = [CBv2LayerKind(attention: .full, headDim: 64, valueHeadDim: 32, kvHeads: 1, queryHeads: 1)]
        let engine = EngineV2(
            model: V28IdleNeverForwardModel(),
            layerKinds: kinds,
            backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: 1 << 20, kvDType: .float32)),
            cacheProvider: CBv2LayerCacheBank(layerKinds: kinds))
        let bridge = EngineV2Bridge(
            engine: engine,
            modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()),
            eosTokenIds: [],
            prefillDeadlineMode: .enforce,
            calibrationPosturePermitsWork: { true })

        #expect(engineHeartbeatNanos(engine) == 0)
        #expect(await bridge.idleResidencyHeartbeat == nil)

        // Nil interval leaves heartbeat off.
        #expect(await bridge.adoptIdleResidencyHeartbeat(nil) == false)
        #expect(engineHeartbeatNanos(engine) == 0)

        // Adopting 1000 ms sets the engine heartbeat and records it on the bridge.
        #expect(await bridge.adoptIdleResidencyHeartbeat(.milliseconds(1000)) == true)
        #expect(await bridge.idleResidencyHeartbeat == .milliseconds(1000))
        #expect(engineHeartbeatNanos(engine) == 1_000_000_000)

        // Shutdown stops the heartbeat cleanly before draining the engine.
        await bridge.shutdown()
        #expect(await bridge.idleResidencyHeartbeat == nil)
        #expect(engineHeartbeatNanos(engine) == 0)
    }

    @Test("adoptIdleResidencyHeartbeat skips non-EngineV2 bridges")
    func adoptIdleResidencyHeartbeatSkipsScriptedEngines() async {
        let bridge = EngineV2Bridge(
            engine: PrefillScriptEngine(),
            modelId: "scripted-model",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()),
            eosTokenIds: [])
        #expect(await bridge.adoptIdleResidencyHeartbeat(.milliseconds(1000)) == false)
        #expect(await bridge.idleResidencyHeartbeat == nil)
        await bridge.shutdown()
    }

    // MARK: - 2. Coalesced EngineV2Runtime Capacity Summary

    @Test("EngineV2Runtime.capacitySummary returns accurate sorted slots for single and multi-slot fleets")
    func coalescedRuntimeCapacitySummary() async {
        let runtime = EngineV2Runtime()
        let engineA = V28CapacityStubEngine(active: 1, waiting: 0, kvCapacity: 4 << 30)
        let engineB = V28CapacityStubEngine(active: 0, waiting: 2, kvCapacity: 2 << 30)
        let bridgeA = EngineV2Bridge(
            engine: engineA, modelId: "model-a",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            kvBytesPerToken: 4_096)
        let bridgeB = EngineV2Bridge(
            engine: engineB, modelId: "model-b",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            kvBytesPerToken: 4_096)

        // Single-slot path (1 coalesced bridge hop).
        await runtime.register(modelId: "model-a", bridge: bridgeA)
        let fleet = EngineV2Runtime.FleetKVContext(
            totalResidentWeightBytes: 8 << 30,
            activationReserveBytes: 2 << 30,
            configReserveBytes: 0,
            physicalBytes: 64 << 30)
        let single = await runtime.capacitySummary(fleetKV: fleet)
        #expect(single.slots.map(\.model) == ["model-a"])
        #expect(single.slots[0].numRunning == 1)
        #expect(single.slots[0].state == "running")

        // Multi-slot path (2 coalesced bridge hops per bridge with cross-slot claim clamping).
        await runtime.register(modelId: "model-b", bridge: bridgeB)
        let multi = await runtime.capacitySummary(fleetKV: fleet)
        #expect(multi.slots.map(\.model) == ["model-a", "model-b"])
        #expect(multi.slots[0].numRunning == 1)
        #expect(multi.slots[1].numWaiting == 2)
        #expect(multi.slots[1].state == "idle")

        await bridgeA.shutdown()
        await bridgeB.shutdown()
    }

    // MARK: - 3. Profile-Matched cancelIfOwned + Native Retirement Notification

    @Test("EngineV2Runtime.cancel immediately cancels profile-matched active row on owning bridge")
    func runtimeCancelCancelsProfileMatchedRow() async throws {
        let runtime = EngineV2Runtime()
        let engineA = PrefillScriptEngine()
        let engineB = PrefillScriptEngine()
        let bridgeA = EngineV2Bridge(
            engine: engineA, modelId: "model-a",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [])
        let bridgeB = EngineV2Bridge(
            engine: engineB, modelId: "model-b",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [])
        await runtime.register(modelId: "model-a", bridge: bridgeA)
        await runtime.register(modelId: "model-b", bridge: bridgeB)

        let profile = RequestProfileBuilder()
        let stream = try await bridgeA.submitTokenized(
            promptTokens: [1, 2, 3],
            request: ChatCompletionRequest(
                model: "model-a", messages: [ChatMessage(role: "user", content: "hi")]),
            requestId: "req-minted-v28",
            firstContentDeadline: nil,
            profile: profile)

        let owned = await runtime.cancel(requestId: "coordinator-uuid-v28", profile: profile)
        #expect(owned == true)
        #expect(engineA.cancelledRequestIDs.count == 1)
        #expect(engineB.cancelledRequestIDs.isEmpty)

        for await _ in stream {}
        await bridgeA.shutdown()
        await bridgeB.shutdown()
    }

    @Test("clearPumpTask notifies performanceUpdates when native retirement identity clears")
    func clearPumpTaskNotifiesOnNativeRetirementRelease() async throws {
        let updates = EnginePerformanceUpdates()
        let changes = updates.changes()
        var iterator = changes.makeAsyncIterator()
        // Drain the initial subscription bootstrap signal.
        _ = await iterator.next()

        let engine = PrefillScriptEngine()
        let bridge = EngineV2Bridge(
            engine: engine, modelId: "native-model",
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [])
        await bridge.setMeasurementActivity(EngineMeasurementActivity(), updates: updates)

        let notified = Task {
            _ = await iterator.next()
            return true
        }
        await bridge.clearPumpTask(id: "native-req-1", releaseNativeIdentity: true)
        #expect(await notified.value == true)
        await bridge.shutdown()
    }

    // MARK: - 4. Warm-Direct WorkFIFO Bypass

    @Test("admitInWorkFIFO runs inline without WorkFIFOGate when queue is empty and all advertised models are resident")
    func workFIFOWarmDirectBypass() async throws {
        let modelId = "warm-model"
        let info = ModelInfo(
            id: modelId,
            modelType: "gemma4",
            quantization: "4bit",
            sizeBytes: 4 << 30,
            estimatedMemoryGb: 4.0)
        let hardware = HardwareInfo(
            machineModel: "Mac16,5", chipName: "Apple M4 Max",
            chipFamily: .m4, chipTier: .max, memoryGb: 64, memoryAvailableGb: 64,
            cpuCores: .init(total: 16, performance: 12, efficiency: 4),
            gpuCores: 40, memoryBandwidthGbs: 546)
        let loop = try ProviderLoop(
            config: .init(
                coordinatorURL: "ws://127.0.0.1:0/ignored",
                hardware: hardware,
                models: [info],
                config: .init(
                    provider: .init(name: "fifo-test", autoUpdate: false),
                    backend: BackendSettings(),
                    coordinator: CoordinatorSettings())))

        // Cold state: advertised model not in modelSlots → must NOT bypass gate.
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == false)
        let coldBox = GateBox()
        await loop.admitInWorkFIFO(requestId: "req-cold", queuedBytes: 0) { gate in
            coldBox.record(hasGate: gate != nil)
        }
        #expect(coldBox.sawGate == true)

        // Warm state: advertised model resident in modelSlots → bypasses Task + WorkFIFOGate.
        let tokenizer = CancelledPrefixTokenizer(prompt: [1, 2, 3])
        let bridge = EngineV2Bridge(
            engine: PrefillScriptEngine(), modelId: modelId,
            tokenizer: TokenizerHandle(tokenizer), eosTokenIds: [])
        await loop.installModelSlotForTesting(
            modelId: modelId,
            container: cancelledPrefixContainer(tokenizer: tokenizer),
            tokenizer: TokenizerHandle(tokenizer),
            engineV2: bridge,
            modelType: "gemma4")
        #expect(await loop.canAdmitInWorkFIFOWarmDirect == true)

        let warmBox = GateBox()
        await loop.admitInWorkFIFO(requestId: "req-warm", queuedBytes: 0) { gate in
            warmBox.record(hasGate: gate != nil)
        }
        #expect(warmBox.sawGate == false)
        await bridge.shutdown()
    }

    // MARK: - Helpers

    private func engineHeartbeatNanos(_ engine: EngineV2) -> UInt64 {
        let loop = engine.loopForTesting
        return loop.onEngineQueueSync { loop.idleHeartbeatNanos }
    }
}

private final class GateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    func record(hasGate: Bool) { lock.withLock { value = hasGate } }
    var sawGate: Bool? { lock.withLock { value } }
}

private final class V28IdleNeverForwardModel: CBv2SteppableModel {
    func forward(tokens: MLXArray, caches: [CBv2AttendingLayerCache]) -> MLXArray {
        preconditionFailure("an idle engine never builds a model graph")
    }
}

private final class V28CapacityStubEngine: CBv2Engine, @unchecked Sendable {
    let active: Int
    let waiting: Int
    let kvCapacity: Int

    init(active: Int, waiting: Int, kvCapacity: Int) {
        self.active = active
        self.waiting = waiting
        self.kvCapacity = kvCapacity
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        continuation.finish()
        return stream
    }
    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(
            activeRequests: active,
            waitingRequests: waiting,
            kvBytesInUse: 0,
            kvBytesCapacity: kvCapacity,
            activeTokens: 0,
            stepsExecuted: 1)
    }
    func updateKVBytesCapacity(_ bytes: Int) {}
    func shutdown() async {}
}
