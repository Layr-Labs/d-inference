import Darwin
import Foundation
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// The read for the registration made by the service (`RegistrationRead`):
/// where in a start it happens, what waits for it, and that everything
/// registered and refused is what a start that read first registers and refuses.
@Suite("The registration's read in the service, a kernel list beside it", .serialized)
struct ListWithReadTests {
    private static let ids = ["test/one", "test/two", "test/unread"]
    private static let settle: Duration = .seconds(60)

    /// What happened, in order.
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var all: [String] { lock.withLock { stored } }
        func add(_ event: String) { lock.withLock { stored.append(event) } }
    }

    /// An address no Mac has (TEST-NET-1): the local API is tried and never
    /// listens, so no test writes this Mac's own `local.json`.
    private static let unbindable = LocalInferenceHTTPConfig(host: "192.0.2.1", port: 8001, authToken: "fixture")

    private static func models(_ hashes: [String: String] = [:]) -> [ModelInfo] {
        ids.map { ModelInfo(id: $0, modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: 1, weightHash: hashes[$0]) }
    }

    /// The last model can't be read: it has a fingerprint and no digest.
    private static let numbers = RegistrationRead.Numbers(
        hashes: ["test/one": String(repeating: "a", count: 64), "test/two": String(repeating: "b", count: 64)],
        fingerprints: ["test/one": "files 1", "test/two": "files 2", "test/unread": "files 3"])

    private static func read(
        _ events: Events, numbers: RegistrationRead.Numbers = Self.numbers,
        while: @escaping @Sendable (_ model: String) -> Void = { _ in }
    ) -> RegistrationRead {
        RegistrationRead(makeReadOnce: { nil }, read: { model, _ in
            events.add("read \(model.id)")
            `while`(model.id)
            return .init(
                hashes: numbers.hashes.filter { $0.key == model.id },
                fingerprints: numbers.fingerprints.filter { $0.key == model.id })
        })
    }

    private static func list(_ events: Events) -> EarlyKernelList {
        EarlyKernelList { id, _ in
            events.add("list \(id)")
            return KernelWarmup(started: true, free: { events.add("list ended") })
        }
    }

    /// A start against a stand-in coordinator; its loads only note themselves.
    private static func start(
        _ events: Events, read: RegistrationRead?, backend: BackendSettings = BackendSettings(startupSelftest: false),
        localEndpoint: LocalInferenceHTTPConfig? = nil
    ) async throws -> ServeLoopFixture {
        let hashes = read == nil ? numbers.hashes : [:]
        let fixture = try await ServeLoopFixture.make(
            models: models(hashes), backend: backend, modelHashes: hashes,
            modelHashFingerprints: read == nil ? numbers.fingerprints : [:], registrationRead: read,
            localEndpoint: localEndpoint)
        await fixture.loop.useKernelList(list(events))
        await fixture.loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
        await fixture.loop.setStartupPreloadLoadOverrideForTesting { events.add("load \($0)") }
        return fixture
    }

    private static func refusing() -> SecurityPosture {
        let bootSecurity = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .disabled)
        return SecurityPosture(
            sipEnabled: bootSecurity.sipAtDefault, rdmaDisabled: true, secureBootEnabled: true,
            authenticatedRootEnabled: true, hardenedRuntimeEnabled: true, antiDebugEnabled: true,
            coreDumpsDisabled: true, envScrubbed: true, bundleSignatureValid: true,
            binaryHash: String(repeating: "a", count: 64), bootSecurity: bootSecurity)
    }

    // MARK: - The order

    @Test("1, 4, 18: list, reads, loads, registration, in this order; every number is where a start that read first has it")
    func registersAsToday() async throws {
        var frames: [String] = []
        var places: [ProviderLoop.NumberPlaces] = []
        for moved in [false, true] {
            let events = Events()
            let fixture = try await Self.start(events, read: moved ? Self.read(events) : nil)
            let task = fixture.start()
            let register = try? await fixture.awaitRegistration()
            let seen = events.all
            let frame = fixture.mock.snapshot().registerFrames.first
            places.append(await fixture.loop.numberPlaces)
            #expect(await !fixture.loop.awaitsLocalAPI, "this start opens none")
            #expect(await fixture.stop(task))
            #expect(register != nil)
            let loads = Self.ids.map { "load \($0)" }
            #expect(seen.filter { $0.hasPrefix("read") } == (moved ? Self.ids.map { "read \($0)" } : []))
            #expect(seen.filter { $0.hasPrefix("list") } == (moved ? ["list test/one", "list ended"] : []))
            // The list and the reads run side by side; every load comes behind both.
            #expect(Array(seen.suffix(moved ? 4 : 3)) == loads + (moved ? ["list ended"] : []), "\(seen)")
            let sent = try #require(frame)
            let message = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
            let models = try #require(message["models"])
            frames.append(String(decoding: try JSONSerialization.data(
                withJSONObject: ["keys": message.keys.sorted(), "models": models],
                options: .sortedKeys), as: UTF8.self))
        }
        #expect(frames[0] == frames[1])
        #expect(frames[0].contains(String(repeating: "b", count: 64)))
        #expect(places[0] == places[1])
        #expect(places[1].live == Self.numbers.hashes && places[1].known == Self.numbers.hashes)
        #expect(places[1].fingerprints == Self.numbers.fingerprints)
        #expect(places[1].advertised == Self.numbers.hashes)
    }

    @Test("2: a Mac whose boot security refuses serving reads nothing, compiles nothing and doesn't connect")
    func aHeldMacReadsNothing() async throws {
        let events = Events()
        let fixture = try await Self.start(events, read: Self.read(events))
        await fixture.loop.setSecurityPostureForTesting(Self.refusing())
        let task = fixture.start()
        #expect(await modelLoadingWaitUntil { await fixture.loop.bootSecurityHoldActive })
        #expect(events.all.isEmpty, "\(events.all)")
        #expect(await fixture.loop.coordinatorClient == nil)
        #expect(await fixture.stop(task))
        #expect(events.all.isEmpty, "\(events.all)")
    }

    @Test("7: a stop during the read ends the start at once: nothing loads or registers, and the list ends")
    func aStopDoesNotWaitForTheRead() async throws {
        let events = Events()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let fixture = try await Self.start(events, read: Self.read(events, while: { _ in gate.wait() }))
        let task = fixture.start()
        #expect(await modelLoadingWaitUntil { events.all.contains("read test/one") })
        let stopped = ContinuousClock.now
        #expect(await fixture.stop(task))
        #expect(ContinuousClock.now - stopped < .seconds(20))
        #expect(Set(events.all) == ["list test/one", "read test/one", "list ended"], "\(events.all)")
        #expect(events.all.count == 3 && events.all.last == "list ended")
        #expect(await !fixture.loop.hasRegistrationNumbers)
    }

    @Test("8: while an add-on holds this Mac the models are read and registered, with no list and no load")
    func anAddonHoldStillReads() async throws {
        let events = Events()
        let fixture = try await Self.start(events, read: Self.read(events))
        await fixture.loop.beginServingDrain(owner: .addonHold)
        let task = fixture.start()
        #expect(try await fixture.awaitRegistration().models.count >= 1)
        #expect(await fixture.stop(task))
        #expect(events.all == Self.ids.map { "read \($0)" }, "\(events.all)")
    }

    @Test("9, 10: the list is the first planned model's; none without a preload")
    func theFirstPlannedModel() async throws {
        for (backend, first) in [
            (BackendSettings(preloadModels: ["test/two", "test/one"], startupSelftest: false), "list test/two"),
            (BackendSettings(startupPreload: false), "read test/one"),
        ] {
            let events = Events()
            let fixture = try await Self.start(events, read: Self.read(events), backend: backend)
            #expect(await fixture.loop.readForRegistration())
            #expect(events.all.contains(first), "\(events.all)")
            #expect(events.all.filter { $0.hasPrefix("list") }.count == (backend.startupPreload ? 1 : 0))
            await fixture.stop(Task {})
        }
    }

    @Test("10: the load of another model ends the list, the load of its own takes it over, once")
    func whoTakesTheList() {
        let events = Events()
        let list = Self.list(events)
        func load(_ id: String) -> KernelWarmup {
            KernelWarmup.start(
                modelID: id, modelType: "gpt_oss", environment: [KernelWarmup.environmentKey: "0"], early: list)
        }
        list.begin(Self.models()[0])
        #expect(!load("test/two").isStarted)
        #expect(events.all == ["list test/one", "list ended"])
        list.begin(Self.models()[0])
        let taken = load("test/one")
        list.end()
        #expect(taken.isStarted && events.all.count == 3, "the load has it now")
        taken.finish()
        #expect(events.all.count == 4)
    }

    @Test("11, 14, 22: the state is there before the read and says that the local API is to come; the read has the check's priority")
    func duringTheRead() async throws {
        let events = Events()
        let gate = DispatchSemaphore(value: 0)
        let fixture = try await Self.start(events, read: Self.read(events, while: { id in
            guard id == "test/one" else { return }
            events.add("priority \(qos_class_self() == QOS_CLASS_USER_INITIATED)")
            gate.wait()
        }), localEndpoint: Self.unbindable)
        let task = fixture.start()
        #expect(await modelLoadingWaitUntil { events.all.contains("priority true") || events.all.contains("priority false") })
        #expect(events.all.contains("priority true"))
        #expect(await modelLoadingWaitUntil { events.all.contains("list test/one") }, "beside the read, not behind it")
        #expect(DaemonStateFile.read(from: fixture.stateFile)?.localAPIStarting == true)
        #expect(await fixture.loop.localServerTask == nil, "no local API yet")
        #expect(await fixture.loop.coordinatorClient == nil)
        gate.signal()
        #expect(try await fixture.awaitRegistration().models.count >= 1)
        #expect(await fixture.loop.localServerTask != nil, "tried behind the read")
        #expect(await modelLoadingWaitUntil { await !fixture.loop.awaitsLocalAPI })
        #expect(await fixture.stop(task))
    }

    // MARK: - Until the numbers are there

    @Test("3, 19: from the beginning no load passes and no local API opens; a model that was read without a digest is another case")
    func refusesUntilRead() async throws {
        let events = Events()
        let fixture = try await Self.start(events, read: Self.read(events, numbers: .init()))
        let loop = fixture.loop
        #expect(await !loop.hasRegistrationNumbers)
        for check in ["the flag", "a load", "the digest's check"] {
            // For this reason, and not because these models aren't on disk.
            var refusal = "none"
            do {
                switch check {
                case "the flag": try await loop.requireRegistrationNumbers()
                case "a load": try await loop.ensureModelLoaded(modelId: "test/one")
                default: try await loop.requireAcceptedWeightDigest(modelId: "test/one", preLoadHash: "any")
                }
            } catch { refusal = "\(error)" }
            #expect(refusal.contains("still checking its model files"), "\(check): \(refusal)")
        }
        await loop.startLocalEndpoint(Self.unbindable)
        #expect(await loop.localServerTask == nil)

        #expect(await loop.readForRegistration())
        #expect(await loop.hasRegistrationNumbers)
        try await loop.requireRegistrationNumbers()
        // No digest known, as for a model that couldn't be read before.
        try await loop.requireAcceptedWeightDigest(modelId: "test/one", preLoadHash: "any")
        await loop.startLocalEndpoint(Self.unbindable)
        #expect(await loop.localServerTask != nil)
        await loop.stopLocalEndpoint()
        await fixture.stop(Task {})
    }

    @Test("19: the flag is asked once more right before connecting: without the numbers nothing registers")
    func nothingRegistersWithoutNumbers() async throws {
        let events = Events()
        let fixture = try await Self.start(events, read: Self.read(events))
        let loop = fixture.loop
        // Taken away behind the read, so that only that last question is left.
        await loop.setStartupPreloadLoadOverrideForTesting { _ in await loop.forgetRegistrationNumbers() }
        let task = Task {
            do {
                try await loop.run()
                events.add("ended")
            } catch {
                events.add("ended: \(error)")
                throw error
            }
        }
        #expect(await modelLoadingWaitUntil {
            !fixture.mock.snapshot().registerFrames.isEmpty || events.all.contains { $0.hasPrefix("ended") }
        })
        #expect(fixture.mock.snapshot().registerFrames.isEmpty, "nothing registered")
        #expect(events.all.contains { $0.contains("still checking its model files") }, "\(events.all)")
        #expect(await fixture.stop(task))
    }

    @Test("13: a start that read first has nothing to wait for and reads nothing")
    func offReadsNothing() async throws {
        let events = Events()
        let fixture = try await Self.start(events, read: nil)
        #expect(await fixture.loop.hasRegistrationNumbers)
        #expect(await fixture.loop.readForRegistration())
        #expect(events.all.isEmpty)
        await fixture.stop(Task {})
        let (once, both) = ([StartupReadOnce.environmentKey: "1"], RegistrationRead.environmentKey)
        #expect(RegistrationRead.isOn(environment: once.merging([both: "1"]) { $1 }))
        for value in [nil, "", "0", "true", " 1"] {
            #expect(!RegistrationRead.isOn(environment: value.map { once.merging([both: $0]) { $1 } } ?? once))
        }
        #expect(!RegistrationRead.isOn(environment: [both: "1"]), "only together with the other one")
    }

    @Test("20: of two models only the damaged one is refused, whichever comes first, and the start goes on with the other",
          arguments: ["test/one", "test/two"])
    func onlyTheDamagedModelIsRefused(damaged: String) async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let ids = ["test/one", "test/two"]
        var (found, manifests): ([String: URL], [ModelManifest]) = ([:], [])
        for id in ids {
            let snapshot = try sandbox.makeSnapshot(String(id.dropFirst("test/".count)))
            manifests.append(try ModelLoadingFixtures.catalogManifest(modelID: id, snapshot: snapshot))
            if id == damaged { try Data("other bytes".utf8).write(to: snapshot.appendingPathComponent("model.safetensors")) }
            found[id] = snapshot
        }
        let snapshots = found
        let events = Events()
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0/ignored", hardware: ModelLoadingFixtures.defaultHardware,
                models: ids.map { ModelLoadingFixtures.model($0) },
                config: ProviderConfig(
                    provider: ProviderSettings(name: "list-with-read-test", memoryReserveGB: 1),
                    backend: BackendSettings(startupSelftest: false)),
                registrationRead: RegistrationRead(
                    makeReadOnce: { StartupReadOnce(mode: .fast) },
                    read: { model, readOnce in
                        let hash = snapshots[model.id].flatMap { readOnce?.computeHash(snapshotDir: $0, modelID: model.id) }
                        return .init(hashes: hash.map { [model.id: $0] } ?? [:])
                    })),
            attestationSigner: nil)
        await loop.useKernelList(Self.list(events))
        await loop.setSpecDecFunnelForTesting(
            SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: ManifestCatalog(manifests: manifests)))
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        await loop.setDaemonStateFileForTesting(sandbox.daemonStateFile)
        await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
        await loop.setStartupPreloadLoadOverrideForTesting { id in
            events.add("load \(id)")
            _ = try await loop.readWeightsForLoad(modelId: id, modelPath: try #require(snapshots[id]))
            events.add("loaded \(id)")
        }
        #expect(await loop.readForRegistration())
        #expect(await loop.runStartupPreloadGateForTesting() == .warm)
        let sound = damaged == "test/one" ? "test/two" : "test/one"
        #expect(events.all.filter { $0.hasPrefix("load ") }.count == 2)
        #expect(events.all.filter { $0.hasPrefix("loaded ") } == ["loaded \(sound)"], "\(events.all)")
        #expect(await loop.modelLoadingLastLoadError()?.message.contains(damaged) == true)
        #expect(await loop.numberPlaces.live.count == 2, "both numbers are registered as before")
        for id in ids { await loop.dropVerifiedWeights(id) }
    }
}

extension ProviderLoop {
    fileprivate struct NumberPlaces: Equatable {
        var live: [String: String]
        var known: [String: String]
        var fingerprints: [String: String]
        var advertised: [String: String]
    }

    fileprivate var numberPlaces: NumberPlaces {
        NumberPlaces(
            live: liveModelHashes, known: modelHashes, fingerprints: modelHashFingerprints,
            advertised: advertisedModels.compactMapValues(\.weightHash))
    }

    fileprivate func forgetRegistrationNumbers() { registrationNumbers = nil }

    fileprivate func useKernelList(_ list: EarlyKernelList) { earlyKernelList = list }
}
