// Copyright © 2026 Eigen Labs.
import Foundation
import Testing
@testable import ProviderCore

private func benchEvent(
    model: String,
    operation: String,
    kind: TelemetryKind = .engineHealth
) -> TelemetryEvent {
    var event = TelemetryEvent(
        source: .provider, severity: .warn, kind: kind,
        message: "engine_v2 slot posture sample")
    event.fields = [
        "component": .string("engine"),
        "operation": .string(operation),
        "backend": .string("engine_v2"),
        "model": .string(model),
        "mtp_enabled": .bool(true),
        "mtp_active": .bool(false),
        "mtp_inactive_reason": .string("inert_kv_unsupported"),
    ]
    return event
}

private func uptimeNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

/// W2-55 benchmark: compare a naive per-event encoding sink with the batched
/// bounded diagnostic sink on the same synthetic diagnostic stream, and
/// measure the daemon-state write gate over a 15-minute 2.5 s tick trace.
@Suite("W2-55 provider telemetry batching benchmark", .serialized)
struct ProviderTelemetryBatchBenchTests {

    @Test("diagnostic event batching benchmark")
    func diagnosticEventBatching() throws {
        let models = [
            "gemma-4-26b-qat-4bit", "qwen4-35b-a3b", "qwen3-35b-a3b-vl-mtp",
            "glm-5.3-flash", "inkling-2-mini", "mimo-v2", "nemotron-super", "deepseek-v4",
        ]
        let operations = ["engine_v2_slot_posture", "engine_v2_kv_backend"]
        let events: [TelemetryEvent] = (0..<20_000).map { i in
            benchEvent(model: models[i % models.count],
                       operation: operations[(i / models.count) % operations.count])
        }
        let encoder = JSONEncoder()

        let naiveStart = uptimeNs()
        var naiveBytes = 0
        for event in events {
            naiveBytes += (try encoder.encode(event)).count + 1
        }
        let naiveNs = uptimeNs() - naiveStart

        let batchStart = uptimeNs()
        var accumulator = ProviderTelemetryBatchAccumulator()
        var batchedBytes = 0
        var batchedWrites = 0
        var bucketsWritten = 0
        var batchLines = 0
        for (index, event) in events.enumerated() {
            let now = 1_000 + Double(index) * 0.004
            if accumulator.record(event, now: now) {
                if let line = accumulator.takeBatch(now: now),
                   let data = try? encoder.encode(line) {
                    batchedBytes += data.count + 1
                    batchedWrites += 1
                    bucketsWritten += line.buckets.count
                    batchLines += 1
                }
            }
        }
        // Final flush at the end of the window.
        if let line = accumulator.takeBatch(now: 2_000) {
            let data = try encoder.encode(line)
            batchedBytes += data.count + 1
            batchedWrites += 1
            bucketsWritten += line.buckets.count
            batchLines += 1
        }
        let batchNs = uptimeNs() - batchStart
        print("W2-55 BENCH batch events=\(events.count) signatures=\(models.count * operations.count) "
            + "naive_bytes=\(naiveBytes) naive_encode_ns=\(naiveNs) batched_bytes=\(batchedBytes) "
            + "batched_writes=\(batchedWrites) batched_buckets=\(bucketsWritten) batched_lines=\(batchLines) "
            + "batch_ns=\(batchNs) byte_reduction=\(String(format: "%.1f", Double(naiveBytes) / Double(max(batchedBytes, 1))))x")

        #expect(batchedWrites >= 1)
        #expect(batchedWrites <= 6)
        #expect(bucketsWritten >= models.count * operations.count)
        #expect(bucketsWritten <= batchedLines * ProviderTelemetryBatch.maxDistinctDiagnostics)
        #expect(batchedBytes * 100 < naiveBytes)
    }

    @Test("daemon-state write gate benchmark")
    func daemonStateWriteGateBenchmark() async throws {
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: HardwareInfo(
                machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4,
                chipTier: .max, memoryGb: 128, memoryAvailableGb: 124,
                cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40, memoryBandwidthGbs: 546),
            models: [],
            config: ProviderConfig(
                provider: ProviderSettings(name: "provider-telemetry-bench", memoryReserveGB: 1),
                backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 2),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)))
        let loop = try ProviderLoop(config: config, attestationSigner: nil)
        let base = await loop.currentDaemonState()
        let encodedBytes = (try? JSONEncoder().encode(base).count) ?? 0

        // 15 minutes at the 2.5 s capacity cadence: 360 ticks. One field changes
        // every 60 ticks (every 150 s), as an idle warm slot's counters would.
        var gate = ProviderTelemetryDaemonStateGate(enabled: true)
        let ticks = 360
        let gateStart = uptimeNs()
        var parentWrites = 0
        var gatedWrites = 0
        var maxStaleness = 0.0
        var lastWriteAt = 0.0
        for tick in 0..<ticks {
            let now = Double(tick) * 2.5
            var state = base
            state.writtenAt = now
            state.stats.requestsServed += UInt64(tick / 60)
            parentWrites += 1
            if gate.shouldWrite(state) {
                gatedWrites += 1
                lastWriteAt = now
            }
            maxStaleness = max(maxStaleness, now - lastWriteAt)
        }
        let gateNs = uptimeNs() - gateStart
        let skipped = parentWrites - gatedWrites
        print("W2-55 BENCH daemon_state ticks=\(ticks) state_bytes=\(encodedBytes) "
            + "parent_writes=\(parentWrites) gated_writes=\(gatedWrites) skipped_writes=\(skipped) "
            + "parent_bytes=\(parentWrites * encodedBytes) gated_bytes=\(gatedWrites * encodedBytes) "
            + "max_staleness_s=\(maxStaleness) gate_ns=\(gateNs)")

        #expect(parentWrites == 360)
        #expect(gatedWrites < parentWrites / 2)
        #expect(maxStaleness < 10)
        #expect(skipped > 0)
    }
}
