import ArgumentParser
import Foundation
import Testing
@testable import ProviderCore
@testable import darkbloom

struct FlashNextReleaseTests {
    static let id = "qwen3.8-flash-next"

    @Test(arguments: [["--teacher-forced-input", "unused"], ["--parity"], ["--sweep"],
                      ["--scheduler-prefill"], ["--arrival-invariance"], ["--scheduler-prefill-decision"], []])
    func benchmarkModesRefuseBeforeDispatch(_ flags: [String]) async throws {
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            var command = try Benchmark.parse(["--model", Self.id] + flags)
            await #expect(throws: FlashNextLoadRefusal.self) { try await command.run() }
        }
    }

    @Test func onlyMeSkipsPersistedSelection() {
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            let flash = ModelInfo(id: Self.id, modelType: "qwen4_exp", sizeBytes: 1, estimatedMemoryGb: 119)
            let gemma = ModelInfo(id: "gemma-4-26b-qat-4bit", modelType: "gemma4", sizeBytes: 1, estimatedMemoryGb: 17)
            let config = ProviderConfig(provider: ProviderSettings(name: "test"),
                backend: BackendSettings(enabledModels: [flash.id, gemma.id]))
            let selected = advertisedModels(from: [flash, gemma], config: config, runtimeCapabilities: [])
            #expect(selected.map(\.id) == [gemma.id])
            let picked = Start.locallyServable([flash, gemma], mtpMode: .off)
            #expect(picked.servable.map(\.id) == [gemma.id])
            #expect(picked.skipped.first?.contains(FlashNextLoadRefusal.code) == true)
        }
    }

    private func fixture(saved: String, types: [String: String] = [:]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, type) in types {
            let key = name.replacingOccurrences(of: "/", with: "--")
            let dir = root.appendingPathComponent("cache/models--\(key)/snapshots/revision")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("{\"model_type\":\"\(type)\"}".utf8).write(to: dir.appendingPathComponent("config.json"))
            try Data([1]).write(to: dir.appendingPathComponent("model.safetensors"))
        }
        let url = root.appendingPathComponent("provider.toml")
        try "[provider]\nname = \"test\"\n[backend]\nmodel_cache_directory = \"cache\"\n\(saved)\n"
            .write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func localWithoutArgumentsFallsBackToSavedSelection() throws {
        let url = try fixture(saved: "enabled_models = [\"\(Self.id)\"]")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let job = try #require(LaunchAgent.ServingJob(arguments: ["cli", "start", "--foreground", "--local"]))
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            #expect(!Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart)
        }
    }

    @Test(arguments: [false, true]) func pinnedEmptyNetworkSelectionDiscoversModels(both: Bool) throws {
        let argv = ["cli", "start", "--foreground", "--model", Self.id] + (both ? ["--local-endpoint"] : [])
        let job = try #require(LaunchAgent.ServingJob(arguments: argv))
        try FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            for pinned in [false, true] {
                let url = try fixture(saved: pinned ? "enabled_models = []" : "", types: ["gemma": "gemma4"])
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                #expect(Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart == pinned)
            }
        }
    }

    @Test(arguments: ["enabled_models = []", "enabled_models = [\"renamed\"]"])
    func relativeCacheRefusesRenamedSnapshot(_ saved: String) throws {
        let url = try fixture(saved: saved, types: ["renamed": "qwen4_exp_text"])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let job = try #require(LaunchAgent.ServingJob(arguments: ["cli", "start", "--local", "--config", url.path]))
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            #expect(!Watchdog.settings(configPath: nil, installedJob: { job }).autoRestart)
        }
    }

    @Test func desktopRefusesBeforeStopDrainOrSave() async throws {
        let url = try fixture(saved: "", types: ["renamed": "qwen4_exp"])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        let api = try Desktop.StartLocal.localAPI(configPath: url.path, ownLivePort: { nil },
            installedPort: { nil }, isFree: { _ in true })
        await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            for id in [Self.id, "renamed"] {
                await #expect(throws: ValidationError.self) {
                    _ = try await Desktop.StartLocal.serve(api, models: [id]) { Issue.record("entered drain") }
                }
            }
        }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func eligibleUltraRecoversResidentSelection() throws {
        let url = try fixture(saved: "enabled_models = [\"renamed\"]", types: ["renamed": "qwen4_exp"])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let job = try #require(LaunchAgent.ServingJob(arguments: ["cli", "start", "--local", "--foreground"]))
        FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: 192, offered: true)) {
                #expect(Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart)
                let model = ModelInfo(id: Self.id, modelType: "qwen4_exp", sizeBytes: 99 << 30, estimatedMemoryGb: 118.8)
                #expect(Start.locallyServable([model], mtpMode: .off).servable.map(\.id) == [Self.id])
            }
        }
    }

    private enum StartProbe: Error { case entered }

    private func runtime(_ family: ChipFamily, _ capabilities: Set<ProviderRuntimeCapability>) -> Start.ReplacementRuntime {
        let hardware = HardwareInfo(machineModel: "Mac", chipName: "Apple \(family.rawValue) Ultra",
            chipFamily: family, chipTier: .ultra, memoryGb: 192, memoryAvailableGb: 180,
            cpuCores: CpuCores(total: 24, performance: 16, efficiency: 8), gpuCores: 60, memoryBandwidthGbs: 800)
        return .init(hardware: hardware, capabilities: capabilities)
    }

    @Test(arguments: [false, true])
    func replacementUsesForegroundCapabilitiesAndMode(flashFirst: Bool) async throws {
        let qwen = ModelRuntimeRequirements.qwen38ConcreteModelID
        let muse = MuseGlimmerModelPolicy.catalogModelID
        let url = try fixture(saved: "", types: [qwen: "qwen3_5", muse: MuseGlimmerModelPolicy.modelType])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try Data(contentsOf: url)
        let api = try Desktop.StartLocal.localAPI(configPath: url.path, ownLivePort: { nil },
            installedPort: { nil }, isFree: { _ in true })
        let cases: [(String, Start.ReplacementRuntime, Bool, Bool)] = [
            (qwen, runtime(.m2, []), false, false),
            (qwen, runtime(.m5, [.appleM5]), false, false),
            (qwen, runtime(.m5, [.appleM5, .mlxNAX]), true, true),
            (muse, runtime(.m2, []), true, false)
        ]
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            try await FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: 192, offered: true)) {
                for (other, host, localOK, networkOK) in cases {
                    let ids = flashFirst ? [Self.id, other] : [other, Self.id]
                    try await Start.$testReplacementRuntime.withValue(host) {
                        for flags in [["--local"], [], ["--local-endpoint"]] {
                            let argv = ["cli", "start", "--foreground"] + flags + ids.flatMap { ["--model", $0] }
                            let job = try #require(LaunchAgent.ServingJob(arguments: argv))
                            let restart = Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart
                            #expect(restart == (flags == ["--local"] ? localOK : networkOK), "\(argv) \(host)")
                        }
                        if localOK {
                            await #expect(throws: StartProbe.self) {
                                _ = try await Desktop.StartLocal.serve(api, models: ids) { throw StartProbe.entered }
                            }
                        } else {
                            await #expect(throws: ValidationError.self) {
                                _ = try await Desktop.StartLocal.serve(api, models: ids) { Issue.record("entered drain") }
                            }
                        }
                    }
                }
            }
        }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test(arguments: [[id], [id, "gemma"], ["gemma", id]])
    func eligibleUltraRequiresResolvedReplacement(_ ids: [String]) async throws {
        let url = try fixture(saved: "", types: [Self.id: "qwen4_exp", "gemma": "gemma4"])
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Data(contentsOf: url)
        let api = try Desktop.StartLocal.localAPI(configPath: url.path, ownLivePort: { nil },
            installedPort: { nil }, isFree: { _ in true })
        let argv = ["cli", "start", "--local", "--foreground"] + ids.flatMap { ["--model", $0] }
        let job = try #require(LaunchAgent.ServingJob(arguments: argv))
        let flash = root.appendingPathComponent("cache/models--\(Self.id)")
        let gemma = root.appendingPathComponent("cache/models--gemma")
        let saved = root.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: flash, to: saved)
        try await FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            try await FlashNextLoadRefusal.$simulatedUltra.withValue(.init(memoryGb: 192, offered: true)) {
                if ids.count > 1 {
                    #expect(Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart)
                    await #expect(throws: StartProbe.self) {
                        _ = try await Desktop.StartLocal.serve(api, models: ids) { throw StartProbe.entered }
                    }
                    try FileManager.default.removeItem(at: gemma)
                }
                #expect(!Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart)
                await #expect(throws: ValidationError.self) {
                    _ = try await Desktop.StartLocal.serve(api, models: ids) { Issue.record("entered drain") }
                }
                #expect(try Data(contentsOf: url) == original)
                try FileManager.default.moveItem(at: saved, to: flash)
                #expect(Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart)
                await #expect(throws: StartProbe.self) {
                    _ = try await Desktop.StartLocal.serve(api, models: ids) { throw StartProbe.entered }
                }
            }
        }
    }

    @Test func watchdogDoesNotRestartAnUnsupportedSelection() throws {
        try FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            for mixed in [false, true] {
                let other = mixed ? ", \"gemma-4-26b-qat-4bit\"" : ""
                let url = try fixture(saved: "enabled_models = [\"\(Self.id)\"\(other)]",
                    types: ["gemma-4-26b-qat-4bit": "gemma4", "gemma4": "gemma4"])
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                #expect(Watchdog.settings(configPath: url.path, installedJob: { nil }).autoRestart == mixed)
                let argv = ["darkbloom", "start", "--local", "--foreground", "--model", Self.id]
                let job = try #require(LaunchAgent.ServingJob(arguments: argv))
                #expect(!Watchdog.settings(configPath: url.path, installedJob: { job }).autoRestart)
                let mixedJob = try #require(LaunchAgent.ServingJob(arguments: argv + ["--model", "gemma4"]))
                #expect(Watchdog.settings(configPath: url.path, installedJob: { mixedJob }).autoRestart)
            }
        }
    }
}
