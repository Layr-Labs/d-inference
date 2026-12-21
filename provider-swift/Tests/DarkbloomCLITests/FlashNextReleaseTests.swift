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
            let dir = root.appendingPathComponent("cache/models--\(name)/snapshots/revision")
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

    @Test func watchdogDoesNotRestartAnUnsupportedSelection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".toml")
        defer { try? FileManager.default.removeItem(at: url) }
        try FlashNextLoadRefusal.$simulateRelease.withValue(true) {
            for mixed in [false, true] {
                let other = mixed ? ", \"gemma-4-26b-qat-4bit\"" : ""
                try "[provider]\nname = \"test\"\n[backend]\nenabled_models = [\"\(Self.id)\"\(other)]\n"
                    .write(to: url, atomically: true, encoding: .utf8)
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
