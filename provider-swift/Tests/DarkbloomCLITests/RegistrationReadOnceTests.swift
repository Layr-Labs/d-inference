import Foundation
import Testing

@testable import ProviderCore
@testable import darkbloom

/// What a start registers with `StartupReadOnce`: the same numbers at the same
/// place, kept reads only for the models its owner chose.
@Suite("Registration with one full read")
struct RegistrationReadOnceTests {
    private static let chosen = "fixture/chosen"
    private static let autopilot = "fixture/autopilot"

    /// Two models on disk, and where each one is.
    private func withModels(_ body: ([ModelInfo], @escaping (String) -> URL?) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("registration-read-once-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ids = [Self.chosen, Self.autopilot]
        for id in ids {
            let snapshot = root.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try Data(#"{"model_type":"gpt_oss"}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
            try Data(id.utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        }
        try body(ids.map { ModelInfo(id: $0, modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: 1) }) {
            root.appendingPathComponent($0, isDirectory: true)
        }
    }

    @Test("9, 10: the numbers and fingerprints are today's, entered at the same place, before any load")
    func registersTheSame() throws {
        try withModels { models, path in
            let today = attachWeightHashes(to: models, resolveLocalPath: path)
            let once = attachWeightHashes(
                to: models, readOnce: StartupReadOnce(mode: .fast), chosen: Set(models.map(\.id)), resolveLocalPath: path)
            #expect(today.hashes.count == 2)
            #expect(once.hashes == today.hashes && once.fingerprints == today.fingerprints)
            #expect(once.0.map(\.weightHash) == today.0.map(\.weightHash))
        }
    }

    @Test("11: only reads of chosen models are kept, never Autopilot's or one of a model with a load of its own")
    func keepsOnlyChosenModels() throws {
        try withModels { models, path in
            let readOnce = StartupReadOnce(mode: .fast)
            _ = attachWeightHashes(to: models, readOnce: readOnce, chosen: [Self.chosen], resolveLocalPath: path)
            #expect(readOnce.holds(Self.chosen) && !readOnce.holds(Self.autopilot))

            // The managed GLM load, MiMo's and Nemotron Super's.
            let snapshot = path(Self.chosen)
            for (id, type) in [(Self.chosen, "glm5_next"), (Self.chosen, "mimo_v2"),
                               (NemotronSuperServingPolicy.modelID, NemotronSuperServingPolicy.modelType)] {
                let own = StartupReadOnce(mode: .fast)
                let model = ModelInfo(id: id, modelType: type, sizeBytes: 1, estimatedMemoryGb: 1)
                let (_, hashes, _) = attachWeightHashes(
                    to: [model], readOnce: own, chosen: [id], resolveLocalPath: { _ in snapshot })
                #expect(hashes[id]?.isEmpty == false)
                #expect(!own.holds(id), "\(type)")
            }
        }
    }

    @Test("6: a start that waits for its availability window keeps no read")
    func aWaitForTheWindowKeepsNothing() throws {
        try withModels { models, path in
            let readOnce = StartupReadOnce(mode: .fast)
            _ = attachWeightHashes(to: models, readOnce: readOnce, chosen: [Self.chosen], resolveLocalPath: path)
            let config = ProviderLoopConfig(
                coordinatorURL: "wss://startup.invalid/ws/provider",
                hardware: HardwareInfo(
                    machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                    memoryGb: 128, memoryAvailableGb: 124,
                    cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4), gpuCores: 40, memoryBandwidthGbs: 546),
                models: models, config: ProviderConfig(provider: ProviderSettings(name: "fixture")), readOnce: readOnce)
            let selection = ScheduledWindowSelection(startup: config, configFileExists: false)
            #expect(readOnce.holds(Self.chosen))
            selection.noteWaitsForWindow()
            #expect(!readOnce.holds(Self.chosen))
        }
    }
}
