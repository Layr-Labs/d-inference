import Foundation
import Testing
@testable import ProviderCore

/// An advertised model that is not warm must be explainable after the fact. Each unload decision leaves a public
/// notice naming the cause only and a record in the daemon state (model, cause, time) that `status` reads; the
/// record keeps the latest eight and survives the state file's coder.
@Suite struct ResidencyEvidenceTests {
    private final class Lines: @unchecked Sendable {
        struct Line { let level: ProviderLogLevel; let visibility: ProviderLogVisibility; let message: String }
        private let lock = NSLock()
        private var lines: [Line] = []
        func append(_ level: ProviderLogLevel, _ visibility: ProviderLogVisibility, _ message: String) {
            lock.withLock { lines.append(Line(level: level, visibility: visibility, message: message)) }
        }
        func snapshot() -> [Line] { lock.withLock { lines } }
    }

    private static func makeLoop(_ lines: Lines) throws -> ProviderLoop {
        let config = ProviderLoopConfig(
            coordinatorURL: "wss://api.darkbloom.dev/ws/provider",
            hardware: HardwareInfo(
                machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                memoryGb: 128, memoryAvailableGb: 124,
                cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40, memoryBandwidthGbs: 546),
            models: [ModelInfo(id: "acme/model-a", modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: 1)],
            config: ProviderConfig(
                provider: ProviderSettings(name: "residency-evidence-test"),
                backend: BackendSettings(), coordinator: CoordinatorSettings()))
        return try ProviderLoop(config: config, attestationSigner: nil, logSinkForTesting: { level, visibility, message in
            lines.append(level, visibility, message)
        })
    }

    @Test func eachUnloadDecisionIsAPublicCauseAndAPrivateRecordCappedAtTheLimit() async throws {
        let lines = Lines()
        let loop = try Self.makeLoop(lines)
        let start = Date(timeIntervalSince1970: 1_000)
        for i in 0..<10 {
            await loop.noteResidencyUnload("acme/model-\(i)", cause: i.isMultiple(of: 2) ? .memory : .slotLimit,
                                           at: start.addingTimeInterval(Double(i)))
        }
        let records = try #require(await loop.currentDaemonState().recentUnloads)
        #expect(records.count == ProviderLoop.recentUnloadLimit)
        #expect(records.first == DaemonState.UnloadRecord(model: "acme/model-2", cause: "memory", at: 1_002))
        #expect(records.last == DaemonState.UnloadRecord(model: "acme/model-9", cause: "slot_limit", at: 1_009))
        let notices = lines.snapshot().filter { $0.level == .notice }
        #expect(notices.count == 10)
        #expect(notices.allSatisfy { $0.visibility == .public && !$0.message.contains("acme/") })
        #expect(notices.last?.message == ResidencyUnloadCause.slotLimit.publicNotice.text)
    }

    @Test func aDaemonThatUnloadedNothingWritesNoRecord() async throws {
        let loop = try Self.makeLoop(Lines())
        #expect(await loop.currentDaemonState().recentUnloads == nil)
    }

    @Test func recordsRoundTripTheStateFileAndOlderFilesStillDecode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        var state = DaemonState(pid: 1, version: "test", writtenAt: 1, startedAt: 1, warmModels: ["acme/model-a"])
        DaemonStateFile.write(state, to: url)
        #expect(DaemonStateFile.read(from: url)?.recentUnloads == nil)
        state.recentUnloads = [.init(model: "acme/model-b", cause: ResidencyUnloadCause.idleTimeout.rawValue, at: 5)]
        DaemonStateFile.write(state, to: url)
        #expect(DaemonStateFile.read(from: url)?.recentUnloads == state.recentUnloads)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"recent_unloads\""))
    }
}
