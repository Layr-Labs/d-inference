import Foundation
import Testing

@testable import ProviderCore
@testable import darkbloom

/// `RegistrationRead` around the service: which starts leave their read to it,
/// what later availability windows register, and what `status`, `doctor` and
/// `local` say until the local API opens.
@Suite("start: the registration's read left to the service")
struct ListWithReadStartTests {
    private static let on = [StartupReadOnce.environmentKey: "1", RegistrationRead.environmentKey: "1"]
    private static let model = ModelInfo(id: "fixture/chosen", modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: 1)

    @Test("12, 13: only with both switches and without Autopilot consent; the numbers are those the start command takes")
    func whichStarts() throws {
        let snapshot = FileManager.default.temporaryDirectory
            .appendingPathComponent("list-with-read-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: snapshot) }
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gpt_oss"}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data("weights".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        func read(_ autopilot: ModelAutopilotSettings, _ environment: [String: String]) -> RegistrationRead? {
            Start.registrationRead(
                of: [Self.model], autopilot: autopilot, environment: environment, verifiedWeightHashesFile: nil,
                resolveLocalPath: { _ in snapshot })
        }
        let consent = ModelAutopilotSettings(
            enabled: true, consentRecorded: true, selectedModels: [Self.model.id], revision: "1")
        #expect(read(consent, Self.on) == nil)
        #expect(read(.init(), [:]) == nil && read(.init(), [StartupReadOnce.environmentKey: "1"]) == nil)
        let moved = try #require(read(.init(), Self.on))
        let (_, hashes, fingerprints) = attachWeightHashes(to: [Self.model], resolveLocalPath: { _ in snapshot })
        #expect(hashes.count == 1)
        let readOnce = try #require(moved.makeReadOnce())
        #expect(moved.read(Self.model, readOnce) == .init(hashes: hashes, fingerprints: fingerprints))
        #expect(readOnce.holds(Self.model.id))
        #expect(moved.makeReadOnce() !== readOnce, "a fresh one for each window that reads")
    }

    @Test("5: until the service is made nothing is read, and the update check lies before that: with an update found nothing was")
    func nothingIsReadBeforeTheService() throws {
        let asked = Asked()
        let made = Start.registrationRead(
            of: [Self.model], autopilot: .init(), environment: Self.on, verifiedWeightHashesFile: nil,
            resolveLocalPath: { _ in
                asked.increment()
                return nil
            })
        let read = try #require(made)
        #expect(asked.value == 0, "leaving the read to the service looks at no file")
        _ = read.makeReadOnce()
        #expect(read.read(Self.model, nil) == .init())
        #expect(asked.value == 2, "the service's own look and read")

        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/darkbloom/Start/StartCommand+Modes.swift"),
            encoding: .utf8)
        let update = try #require(source.range(of: "try await runStartupAutoUpdate(coordinatorURL: coordinatorURL)"))
        for service in ["try await runScheduled(", "let loop = try ProviderLoop(config: loopConfig)"] {
            let begins = try #require(source.range(of: service)).lowerBound
            #expect(update.upperBound < begins, "\(service)")
        }
    }

    @Test("15, 16, 17: later windows register the numbers of the read; a window that closed during it leaves the read to the next")
    func laterWindows() throws {
        let numbers = RegistrationRead.Numbers(hashes: [Self.model.id: "hash"], fingerprints: [Self.model.id: "files"])
        let config = ProviderLoopConfig(
            coordinatorURL: "wss://startup.invalid/ws/provider",
            hardware: HardwareInfo(
                machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                memoryGb: 128, memoryAvailableGb: 124,
                cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4), gpuCores: 40, memoryBandwidthGbs: 546),
            models: [Self.model], config: ProviderConfig(provider: ProviderSettings(name: "fixture")),
            registrationRead: RegistrationRead(makeReadOnce: { nil }, read: { _, _ in numbers }))
        var selection = ScheduledWindowSelection(startup: config, configFileExists: false)
        // A wait for the window comes before the read in this order.
        selection.noteWaitsForWindow()
        for _ in 0 ..< 2 {
            // Closed while it read: nothing to note.
            let window = try selection.nextWindowConfiguration()
            #expect(window.registrationRead != nil && window.modelHashes.isEmpty)
        }
        selection.noteRegistrationNumbers(numbers)
        for _ in 0 ..< 2 {
            let window = try selection.nextWindowConfiguration()
            #expect(window.registrationRead == nil)
            #expect(window.modelHashes == numbers.hashes && window.modelHashFingerprints == numbers.fingerprints)
            #expect(window.models.map(\.weightHash) == ["hash"])
        }
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    private static func state(starting: Bool?) -> DaemonState {
        var state = DaemonState(pid: 4_242, version: "test", writtenAt: 0, startedAt: 0, runtimeCapabilities: [])
        state.localAPIStarting = starting
        return state
    }

    @Test("22: status says that the local API is about to open, and offers no other start")
    func status() throws {
        func lines(_ state: DaemonState) -> [String] {
            Status.servingLines(state: state, liveEndpoint: nil, route: nil, accountKeySaved: { false })
        }
        #expect(lines(Self.state(starting: true))
            == ["Serving: Darkbloom and you, shared — starting: the local API opens once the models are checked"])
        #expect(lines(Self.state(starting: nil)).first?.contains("network only") == true, "as before")
        // Older readers ignore the entry, and older states don't have it.
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        for starting in [true, nil] {
            let data = try encoder.encode(Self.state(starting: starting))
            #expect(String(decoding: data, as: UTF8.self).contains("localApiStarting") == (starting == true))
            #expect(try decoder.decode(DaemonState.self, from: data).localAPIStarting == starting)
        }
    }

    @Test("23: doctor takes it for Darkbloom and you, and warns of nothing")
    func doctor() {
        for (starting, mode) in [(true, LocalSettings.Mode.both), (nil, .network)] as [(Bool?, LocalSettings.Mode)] {
            let doctor = DoctorLocalAPI(facts: .init(
                saved: LocalSettings(mode: .both, port: 8001), running: Self.state(starting: starting)))
            #expect(doctor.runningMode == mode)
            let words = doctor.lines(networkChecks: true).filter { $0.message.contains(Status.localAPIStartingWords) }
            #expect(words.count == (starting == true ? 1 : 0))
            #expect(words.allSatisfy { $0.level == .info && $0.fix == nil })
        }
    }

    @Test("24: local says so and offers no switch; the network alone, and an open local API, are as before")
    func local() {
        func now(_ starting: Bool?, live: Bool = false) -> Local.ServingNow {
            Local.servingNow(
                running: Self.state(starting: starting), alive: { _ in true }, installedJob: .both, jobLoaded: true,
                savedMode: .both, liveLocalAPI: live)
        }
        #expect(now(true) == .darkbloomStarting)
        #expect(now(nil) == .darkbloom && now(true, live: true) == .darkbloom)
        #expect(Local.plan(json: false, paired: false, pairServesLocalOnly: false, serving: .darkbloomStarting) == .sayStarting)
        #expect(Local.plan(json: true, paired: false, pairServesLocalOnly: false, serving: .darkbloomStarting) == .show)
    }
}
