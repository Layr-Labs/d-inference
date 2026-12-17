import DarkbloomFanCore
import DarkbloomHardwareLoad
import Foundation
import Testing

@testable import ProviderHardwareTelemetry

let fixtureTopology = HardwareTopology(
    chip: "Apple M4 Max", model: "Mac16,5",
    cpu: .init(
        tiers: [
            .init(level: 0, name: "Performance", kind: .performance, cores: 12),
            .init(level: 1, name: "Efficiency", kind: .efficiency, cores: 4),
        ], clusters: []),
    gpu: HardwareTopology.GPU(cores: 40, groups: [10, 10, 10, 10], maxMHz: 1578),
    anePresent: true, memoryTotalBytes: 128 << 30)

func fixtureSample(
    cpuLoad: [Double] = [0.2, 0.4], gpuUtilization: Double? = 0.5,
    gpuFrequencyMHz: Double? = 1200, gpuPowerW: Double? = 42.5,
    providerShare: Double? = 0.25, gpuMemory: UInt64? = 1024,
    aneActive: Double? = 0.5, aneBandwidth: Double? = 12.5, anePower: Double? = 3.25,
    memoryUsed: UInt64? = 2048, memoryWired: UInt64? = 1024,
    pressure: MemoryPressure? = .normal, memoryBandwidth: Double? = 100,
    thermal: ThermalState = .fair
) -> HardwareSample {
    var sample = HardwareSample(
        sampledAt: Date(timeIntervalSince1970: 1_800_000_000),
        interval: .milliseconds(1000),
        cpuLoad: cpuLoad,
        gpu: .init(
            utilization: gpuUtilization, frequencyMHz: gpuFrequencyMHz, powerW: gpuPowerW,
            providerShare: providerShare, memoryInUseBytes: gpuMemory),
        ane: .init(active: aneActive, bandwidthGBps: aneBandwidth, powerW: anePower),
        memory: .init(
            usedBytes: memoryUsed, wiredBytes: memoryWired, pressure: pressure,
            bandwidthGBps: memoryBandwidth),
        thermal: thermal, providerRunning: true)
    sample.capabilities = [:]
    return sample
}

func fixtureFans() -> FanTelemetryReading {
    FanTelemetryReading(
        fans: [
            .init(
                index: 0, actualRPM: 1500, minimumRPM: 1200, maximumRPM: 5000,
                targetRPM: 1400, mode: "automatic"),
            .init(
                index: 1, actualRPM: 1600, minimumRPM: 1300, maximumRPM: 5500,
                targetRPM: 1500, mode: "manual"),
        ],
        temperatures: [
            .init(sensor: "Tg0G", celsius: 50.5),
            .init(sensor: "Tg0H", celsius: 48.25),
        ])
}

final class RecordingSMCBackend: SMCBackend, @unchecked Sendable {
    private struct Entry {
        let info: SMCKeyInfo
        let bytes: [UInt8]
    }

    private let lock = NSLock()
    private var entries: [SMCKey: Entry] = [:]
    private var operations: [String] = []

    var writes: Int { lock.withLock { operations.filter { $0 == "write" }.count } }
    var keyInfos: Int { lock.withLock { operations.filter { $0 == "keyInfo" }.count } }
    var reads: Int { lock.withLock { operations.filter { $0 == "read" }.count } }

    func setUI8(_ key: SMCKey, _ value: UInt8) {
        set(key, info: SMCKeyInfo(dataSize: 1, dataType: try! SMCDataType("ui8 ")), bytes: [value])
    }

    func setFloat(_ key: SMCKey, _ value: Double) {
        set(
            key, info: SMCKeyInfo(dataSize: 4, dataType: try! SMCDataType("flt ")),
            bytes: try! SMCValue.float32Bytes(value, key: key))
    }

    private func set(_ key: SMCKey, info: SMCKeyInfo, bytes: [UInt8]) {
        lock.withLock { entries[key] = Entry(info: info, bytes: bytes) }
    }

    func remove(_ key: SMCKey) {
        lock.withLock { entries.removeValue(forKey: key) }
    }

    func keyInfo(for key: SMCKey) throws -> SMCKeyInfo {
        try lock.withLock {
            operations.append("keyInfo")
            guard let entry = entries[key] else { throw SMCError.keyNotFound(key) }
            return entry.info
        }
    }

    func read(_ key: SMCKey) throws -> SMCValue {
        try lock.withLock {
            operations.append("read")
            guard let entry = entries[key] else { throw SMCError.keyNotFound(key) }
            return try SMCValue(key: key, info: entry.info, bytes: entry.bytes)
        }
    }

    func write(_ key: SMCKey, bytes: [UInt8]) throws {
        try lock.withLock {
            operations.append("write")
            throw SMCError.notPrivileged(operation: .writeBytes, key: key)
        }
    }
}

func fixtureFanBackend(fanCount: Int = 2, mode: UInt8 = 0) -> RecordingSMCBackend {
    let backend = RecordingSMCBackend()
    backend.setUI8("FNum", UInt8(fanCount))
    for index in 0..<fanCount {
        backend.setFloat(try! SMCKey("F\(index)Ac"), 1_500 + Double(index * 100))
        backend.setFloat(try! SMCKey("F\(index)Mn"), 1_200 + Double(index * 100))
        backend.setFloat(try! SMCKey("F\(index)Mx"), 5_000 + Double(index * 500))
        backend.setFloat(try! SMCKey("F\(index)Tg"), 1_400 + Double(index * 100))
        backend.setUI8(try! SMCKey("F\(index)Md"), mode)
    }
    backend.setUI8("Ftst", 0)
    backend.setFloat("Tg0G", 50)
    backend.setFloat("Tg0H", 48)
    return backend
}

func expectPrometheusShapedLines(_ body: String) {
    let shape =
        #/^(?:# (?:TYPE|HELP) .+|[a-zA-Z_:][a-zA-Z0-9_:]*(?:\{[^}]*\})? -?(?:[0-9][0-9eE+\-.]*|Inf|NaN))$/#
    for line in body.split(separator: "\n", omittingEmptySubsequences: false) where !line.isEmpty {
        #expect(line.wholeMatch(of: shape) != nil, "malformed line: \(line.debugDescription)")
    }
}
