// Copyright © 2026 Eigen Labs.
import Foundation
import Testing
@testable import ProviderCore

private final class BatchWriteCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [Data] = []

    var lines: [Data] { lock.withLock { _lines } }

    func writer() -> @Sendable (Data) -> Bool {
        { [weak self] data in
            guard let self else { return false }
            self.lock.withLock { self._lines.append(data) }
            return true
        }
    }
}

private final class FakeBatchClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double

    init(_ value: Double = 1_000) { self.value = value }

    func now() -> Double { lock.withLock { value } }
    func advance(_ seconds: Double) { lock.withLock { value += seconds } }
}

private func diagnosticEvent(
    kind: TelemetryKind = .engineHealth,
    severity: TelemetrySeverity = .warn,
    operation: String = "engine_v2_slot_posture",
    model: String = "gemma-4-26b-qat-4bit",
    extra: [String: AnyCodableValue] = [:]
) -> TelemetryEvent {
    var event = TelemetryEvent(
        source: .provider, severity: severity, kind: kind,
        message: "free-form message that must never be persisted")
    var fields: [String: AnyCodableValue] = [
        "component": .string("engine"),
        "operation": .string(operation),
        "model": .string(model),
    ]
    for (key, value) in extra { fields[key] = value }
    event.fields = fields
    event.requestId = "request-secret-id"
    event.machineId = "machine-secret-id"
    event.accountId = "account-secret-id"
    event.stack = "stack-secret"
    return event
}

@Suite("Provider telemetry batch sink and state write gate", .serialized)
struct ProviderTelemetryBatchTests {

    @Test("switch is on by default with off-word rollback, and forwarded to the job")
    func switchParsingAndForwarding() {
        let key = ProviderTelemetryBatch.environmentKey
        #expect(key == "DARKBLOOM_PROVIDER_TELEMETRY_BATCH")
        #expect(ProviderTelemetryBatch.isEnabled(environment: [:]))
        for on in ["", "1", "on", " TRUE ", "Yes\n", "2", "enabled"] {
            #expect(ProviderTelemetryBatch.isEnabled(environment: [key: on]), "\(on.debugDescription)")
        }
        for off in ["0", "off", "false", "no", " OFF ", "\tfalse\n"] {
            #expect(!ProviderTelemetryBatch.isEnabled(environment: [key: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test("only allowlisted diagnostic labels are projected; free-form and identity fields are dropped")
    func projectionDropsPrivateAndUnlistedFields() {
        var event = diagnosticEvent(extra: [
            "mtp_active": .bool(true),
            "pressure": .string("critical"),
            "reason": .string("contains a secret prompt with spaces"),
            "peak_memory_bytes": .int64(123),
            "prompt": .string("private prompt"),
        ])
        event.fields?["operation"] = .string("engine_v2_slot_posture")
        var accumulator = ProviderTelemetryBatchAccumulator()
        let shouldFlush = accumulator.record(event, now: 10)
        #expect(!shouldFlush)
        let line = accumulator.takeBatch(now: 12)
        #expect(line?.events == 1)
        #expect(line?.overflowed == 0)
        let bucket = line?.buckets.first
        #expect(bucket?.kind == "engine_health")
        #expect(bucket?.severity == "warn")
        #expect(bucket?.labels == [
            "component": "engine",
            "operation": "engine_v2_slot_posture",
            "model": "gemma-4-26b-qat-4bit",
            "mtp_active": "true",
            "pressure": "critical",
        ])
        let encoded = String(decoding: (try? JSONEncoder().encode(line)) ?? Data(), as: UTF8.self)
        for secret in ["secret", "private prompt", "prompt", "machine", "account", "stack", "request-secret"] {
            #expect(!encoded.contains(secret), "\(secret) leaked into \(encoded)")
        }
    }

    @Test("a tool call schema count keeps its cause and action")
    func schemaGuardEventsKeepCauseAndAction() throws {
        for cause in ToolCallSchemaGuard.Cause.allCases {
            for action in ToolCallSchemaGuard.Action.allCases {
                var accumulator = ProviderTelemetryBatchAccumulator()
                _ = accumulator.record(
                    ToolCallSchemaGuard.telemetryEvent(model: "qwen4-35b-a3b", cause: cause, action: action), now: 1)
                let bucket = try #require(accumulator.takeBatch(now: 2)?.buckets.first)
                #expect(bucket.labels == [
                    "component": "engine", "operation": "tool_call_schema_guard", "model": "qwen4-35b-a3b",
                    "cause": cause.rawValue, "action": action.rawValue,
                ])
            }
        }
    }

    @Test("free-form custom and log events are not persisted")
    func customAndLogKindsAreDropped() {
        var accumulator = ProviderTelemetryBatchAccumulator()
        let custom = TelemetryEvent(source: .provider, severity: .info, kind: .custom, message: "custom")
        let log = TelemetryEvent(source: .provider, severity: .info, kind: .log, message: "log")
        let customFlushed = accumulator.record(custom, now: 1)
        let logFlushed = accumulator.record(log, now: 1)
        let emptyBatch = accumulator.takeBatch(now: 2)
        #expect(!customFlushed)
        #expect(!logFlushed)
        #expect(emptyBatch == nil)
    }

    @Test("repeated diagnostics aggregate into bounded buckets with overflow accounting")
    func aggregationAndBounds() throws {
        var accumulator = ProviderTelemetryBatchAccumulator(maxDistinct: 2, maxEvents: 10)
        let r1 = accumulator.record(diagnosticEvent(model: "gemma-4-26b-qat-4bit"), now: 100)
        let r2 = accumulator.record(diagnosticEvent(model: "gemma-4-26b-qat-4bit"), now: 101)
        let r3 = accumulator.record(diagnosticEvent(model: "qwen4-35b-a3b"), now: 102)
        let r4 = accumulator.record(diagnosticEvent(model: "third-model"), now: 103)
        let r5 = accumulator.record(diagnosticEvent(model: "fourth-model"), now: 104)
        #expect(!r1)
        #expect(!r2)
        #expect(!r3)
        #expect(!r4)
        #expect(!r5)
        let taken = accumulator.takeBatch(now: 110)
        let line = try #require(taken)
        #expect(line.events == 5)
        #expect(line.overflowed == 2)
        #expect(line.buckets.count == 2)
        #expect(line.buckets.first?.labels["model"] == "gemma-4-26b-qat-4bit")
        #expect(line.buckets.first?.count == 2)
        #expect(line.buckets.first?.firstSeenAt == 100)
        #expect(line.buckets.first?.lastSeenAt == 101)
        #expect(line.windowStart == 100)
        #expect(line.windowEnd == 110)
        let drained = accumulator.takeBatch(now: 111)
        #expect(drained == nil)
    }

    @Test("the batch flush threshold is enforced")
    func flushThreshold() {
        var accumulator = ProviderTelemetryBatchAccumulator(maxDistinct: 8, maxEvents: 3)
        let f1 = accumulator.record(diagnosticEvent(), now: 1)
        let f2 = accumulator.record(diagnosticEvent(), now: 2)
        let f3 = accumulator.record(diagnosticEvent(), now: 3)
        #expect(!f1)
        #expect(!f2)
        #expect(f3)
    }

    @Test("sink batches queued events into one write and flushes on shutdown")
    func sinkBatchesAndFlushes() async throws {
        let capture = BatchWriteCapture()
        let clock = FakeBatchClock(500)
        let sink = ProviderTelemetryBatchSink(
            flushInterval: 0,
            clock: { clock.now() },
            writer: capture.writer(),
            scheduleTimer: false)
        let client = TelemetryClient(batchSink: sink)
        for _ in 0..<4 {
            client.emit(kind: .engineHealth, severity: .warn, message: "not stored",
                        fields: ["operation": .string("engine_v2_slot_posture"),
                                 "model": .string("gemma-4-26b-qat-4bit")])
            clock.advance(1)
        }
        client.emit(diagnosticEvent(kind: .oom, severity: .error, operation: "oom_launch",
                                    extra: ["pressure": .string("critical")]))
        await client.shutdown()
        #expect(capture.lines.count == 1)
        let line = try? JSONDecoder().decode(ProviderTelemetryBatch.Line.self, from: #require(capture.lines.first))
        #expect(line?.schema == 1)
        #expect(line?.events == 5)
        #expect(line?.buckets.count == 2)
        #expect(line?.buckets.contains { $0.kind == "oom" && $0.labels["pressure"] == "critical" } == true)
        sink.flush()
        #expect(capture.lines.count == 1)
    }

    @Test("file writer stays owner-only, bounded, newest-first and refuses symlinks")
    func writerBoundsAndSafety() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-telemetry-batch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("provider-telemetry.jsonl")
        let writer = ProviderTelemetryBatchWriter(url: file, maxFileBytes: 320, retainedBytes: 180)
        for i in 0..<12 {
            let line = Data("{\"seq\":\(i),\"padding\":\"abcdefghijklmnopqrstuvwxyz\"}".utf8)
            #expect(writer.append(line))
            #expect(FileManager.default.fileExists(atPath: file.path))
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((attrs[.posixPermissions] as? NSNumber)?.uint16Value == 0o600)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            #expect(size <= 320)
        }
        let contents = try String(contentsOf: file, encoding: .utf8)
        let lines = contents.split(separator: "\n")
        #expect(!lines.isEmpty)
        #expect(lines.last == "{\"seq\":11,\"padding\":\"abcdefghijklmnopqrstuvwxyz\"}")
        for line in lines {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil)
        }

        let link = root.appendingPathComponent("link.jsonl")
        let target = root.appendingPathComponent("target.jsonl")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let unsafeWriter = ProviderTelemetryBatchWriter(url: link)
        let before = try Data(contentsOf: target)
        #expect(!unsafeWriter.append(Data("{\"x\":1}".utf8)))
        #expect(try Data(contentsOf: target) == before)
    }

    @Test("daemon-state gate: off always writes, on skips writtenAt-only and writes changes immediately")
    func daemonStateGatePure() {
        func state(at writtenAt: Double, active: Bool = false) -> DaemonState {
            DaemonState(pid: 4242, version: "test", writtenAt: writtenAt, startedAt: 1_000,
                        inferenceActive: active, runningRequests: [])
        }
        var off = ProviderTelemetryDaemonStateGate(enabled: false)
        for i in 0..<4 {
            let offShouldWrite = off.shouldWrite(state(at: 2_000 + Double(i)))
            #expect(offShouldWrite)
        }
        var on = ProviderTelemetryDaemonStateGate(enabled: true)
        let w1 = on.shouldWrite(state(at: 2_000))
        #expect(w1)
        let w2 = on.shouldWrite(state(at: 2_002.5))
        #expect(!w2)
        let w3 = on.shouldWrite(state(at: 2_005))
        #expect(!w3)
        let w4 = on.shouldWrite(state(at: 2_007.5))
        #expect(w4)
        let w5 = on.shouldWrite(state(at: 2_008, active: true))
        #expect(w5)
        let w6 = on.shouldWrite(state(at: 2_009, active: true))
        #expect(!w6)
        let w7 = on.shouldWrite(state(at: 2_006, active: true))
        #expect(w7)
        on.writeFailed()
        let w8 = on.shouldWrite(state(at: 2_009, active: true))
        #expect(w8)
    }

    @Test("daemon-state gate reduces idle 2.5 s capacity-tick writes by 3x within the 10 s staleness floor")
    func daemonStateWriteSimulation() {
        var on = ProviderTelemetryDaemonStateGate(enabled: true)
        var parentWrites = 0
        var gatedWrites = 0
        var lastWriteAt = 0.0
        for tick in 0..<24 {
            let now = Double(tick) * 2.5
            let state = DaemonState(pid: 1, version: "test", writtenAt: now, startedAt: 0,
                                    inferenceActive: false, runningRequests: [])
            parentWrites += 1
            if on.shouldWrite(state) {
                gatedWrites += 1
                lastWriteAt = now
            }
            #expect(now - lastWriteAt < 10)
        }
        #expect(parentWrites == 24)
        #expect(gatedWrites == 8)
    }

    private func makeLoop() throws -> ProviderLoop {
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: HardwareInfo(
                machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4,
                chipTier: .max, memoryGb: 128, memoryAvailableGb: 124,
                cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40, memoryBandwidthGbs: 546),
            models: [],
            config: ProviderConfig(
                provider: ProviderSettings(name: "provider-telemetry-batch-test", memoryReserveGB: 1),
                backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 2),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)))
        return try ProviderLoop(config: config, attestationSigner: nil)
    }

    @Test("off: ProviderLoop writes every daemon-state snapshot; on: skips unchanged and writes changes")
    func providerLoopIntegration() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-telemetry-loop-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("daemon-state.json")
        let loop = try makeLoop()
        await loop.installTelemetryBatchTestStateFile(file, gate: .init(enabled: true, refreshSeconds: 7))

        await loop.writeDaemonState()
        let first = try #require(DaemonStateFile.read(from: file))
        await loop.writeDaemonState()
        let second = try #require(DaemonStateFile.read(from: file))
        #expect(second.writtenAt == first.writtenAt)

        let state = await loop.state
        state.registeredModelIDs = ["changed-model"]
        await loop.writeDaemonState()
        let changed = try #require(DaemonStateFile.read(from: file))
        #expect(changed.registeredModels?.models == ["changed-model"])
        #expect(changed.writtenAt >= first.writtenAt)

        await loop.installTelemetryBatchTestStateFile(file, gate: .init(enabled: false))
        await loop.writeDaemonState()
        let offWrite = try #require(DaemonStateFile.read(from: file))
        #expect(offWrite.registeredModels?.models == ["changed-model"])
    }
}

private extension ProviderLoop {
    func installTelemetryBatchTestStateFile(
        _ url: URL,
        gate: ProviderTelemetryDaemonStateGate
    ) {
        daemonStateFileOverride = url
        providerTelemetryDaemonStateGate = gate
    }
}
