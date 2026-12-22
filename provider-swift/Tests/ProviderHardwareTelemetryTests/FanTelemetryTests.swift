import DarkbloomFanCore
import Foundation
import Testing

@testable import ProviderHardwareTelemetry

private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    var date: Date { lock.withLock { current } }
}

@Suite("Read-only SMC fan telemetry")
struct FanTelemetryTests {
    @Test("reads fans and GPU temperatures without ever writing SMC")
    func readOnlySnapshot() throws {
        let backend = fixtureFanBackend()
        let reader = ReadOnlySMCFanTelemetry(
            makeBackend: { backend }, brandString: "Apple M4 Max")
        let reading = try #require(reader.readTelemetry())
        #expect(reading.fans.map(\.index) == [0, 1])
        #expect(reading.fans[0].actualRPM == 1500)
        #expect(reading.fans[0].targetRPM == 1400)
        #expect(reading.fans[0].mode == "automatic")
        #expect(reading.fans[1].actualRPM == 1600)
        #expect(reading.temperatures.map(\.sensor) == ["Tg0G", "Tg0H"])
        #expect(reading.temperatures[0].celsius == 50)
        #expect(backend.writes == 0)
    }

    @Test("discovery inventory is cached across reads")
    func inventoryCached() throws {
        let backend = fixtureFanBackend()
        let reader = ReadOnlySMCFanTelemetry(
            makeBackend: { backend }, brandString: "Apple M4 Max")
        let first = try #require(reader.readTelemetry())
        let infosAfterFirst = backend.keyInfos
        let readsAfterFirst = backend.reads
        let second = try #require(reader.readTelemetry())
        #expect(second == first)
        #expect(backend.keyInfos == infosAfterFirst)
        #expect(backend.reads > readsAfterFirst)
        #expect(backend.writes == 0)
    }

    @Test("mode values map to closed labels")
    func modeLabels() throws {
        for (raw, label) in [(UInt8(0), "automatic"), (1, "manual"), (3, "system"), (2, "unknown")] {
            let backend = fixtureFanBackend(fanCount: 1, mode: raw)
            let reader = ReadOnlySMCFanTelemetry(
                makeBackend: { backend }, brandString: "Apple M4 Max")
            let reading = try #require(reader.readTelemetry())
            #expect(reading.fans.first?.mode == label)
        }
    }

    @Test("backend failure returns nil, backs off, and retries after the backoff")
    func failureBackoff() {
        let attempts = CounterBox()
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let reader = ReadOnlySMCFanTelemetry(
            makeBackend: {
                attempts.increment()
                throw SMCError.serviceNotFound
            },
            brandString: "Apple M4 Max",
            failureBackoff: 60,
            now: { clock.date })
        #expect(reader.readTelemetry() == nil)
        #expect(attempts.count == 1)
        clock.advance(10)
        #expect(reader.readTelemetry() == nil)
        #expect(attempts.count == 1)
        clock.advance(60)
        #expect(reader.readTelemetry() == nil)
        #expect(attempts.count == 2)
    }

    @Test("a failed SMC read resolves to nil rather than throwing and still never writes")
    func readFailureIsNil() {
        let backend = fixtureFanBackend(fanCount: 1)
        backend.remove("F0Ac")
        let reader = ReadOnlySMCFanTelemetry(
            makeBackend: { backend }, brandString: "Apple M4 Max", failureBackoff: 0)
        #expect(reader.readTelemetry() == nil)
        #expect(backend.writes == 0)
    }
}

@Suite("Hardware telemetry runtime")
struct HardwareTelemetryRuntimeTests {
    @Test("runtime composes sample and fan telemetry into valid metrics")
    func runtimeComposes() async {
        let runtime = HardwareTelemetryRuntime(
            topology: fixtureTopology,
            sample: { fixtureSample() },
            fanReader: StaticFanReader(reading: fixtureFans()))
        let text = await runtime.prometheusMetrics()
        expectPrometheusShapedLines(text)
        #expect(text.contains(#"darkbloom_hardware_gpu_power_watts{chip_family="m4"} 42.500"#))
        #expect(text.contains(#"darkbloom_hardware_fan_actual_rpm{chip_family="m4",fan="0"} 1500.000"#))
        #expect(text.contains(#"darkbloom_hardware_thermal_state{chip_family="m4",state="fair"} 1"#))
    }

    @Test("runtime with no sample and no fans renders nothing")
    func runtimeEmpty() async {
        let runtime = HardwareTelemetryRuntime(
            topology: fixtureTopology,
            sample: { nil },
            fanReader: StaticFanReader(reading: nil))
        #expect(await runtime.prometheusMetrics() == "")
    }
}

private struct StaticFanReader: FanTelemetryReadingProviding {
    let reading: FanTelemetryReading?
    func readTelemetry() -> FanTelemetryReading? { reading }
}
