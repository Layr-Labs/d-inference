import Darwin
import Foundation
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// What happened, in order.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var all: [String] { lock.withLock { stored } }
    func add(_ event: String) { lock.withLock { stored.append(event) } }
    func has(_ start: String) -> Bool { all.contains { $0.hasPrefix(start) } }
    func only(_ start: String) -> [String] { all.filter { $0.hasPrefix(start) } }
    func index(_ event: String) -> Int { all.firstIndex { $0.hasPrefix(event) } ?? .max }
}

/// Reads wait at it on their own thread until it opens for their model.
private final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen: Set<String>
    init(open: Set<String> = []) { isOpen = open }
    func pass(_ id: String) {
        condition.withLock { while !isOpen.contains(id) { condition.wait() } }
    }
    func open(_ ids: String...) {
        condition.withLock {
            isOpen.formUnion(ids)
            condition.broadcast()
        }
    }
}

private func until(_ limit: Duration = .seconds(30), _ condition: @Sendable () async -> Bool) async -> Bool {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < limit {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

private func aMoment() async { try? await Task.sleep(for: .milliseconds(200)) }

/// Whether a timing gets to begin, tried on a thread of its own: it blocks the
/// one it is called on.
private func timingBegins(_ reads: StartupModelReads?, within limit: Duration = .seconds(10)) async -> Bool {
    let events = Events()
    Thread.detachNewThread {
        reads?.timingBegins()
        events.add("timing")
    }
    return await until(limit) { events.has("timing") }
}

private func priority() -> String { qos_class_self() == QOS_CLASS_USER_INITIATED ? "high" : "low" }

/// The one place that begins the reads of a start that loads model by model.
@Suite("Reads of a start that loads model by model", .serialized)
struct StartupModelReadsTests {
    private final class Filed: @unchecked Sendable {
        weak var reads: StartupModelReads?
        private let lock = NSLock()
        private var stored: RegistrationRead.Numbers?
        var all: RegistrationRead.Numbers? { lock.withLock { stored } }
        func file(_ id: String, _ numbers: RegistrationRead.Numbers) {
            let every = reads?.entered(id, numbers)
            lock.withLock { stored = every ?? stored }
        }
    }

    private static func make(
        _ ids: [String], _ events: Events, gate: Gate? = nil, ceiling: Duration = .seconds(600)
    ) -> (reads: StartupModelReads, filed: Filed) {
        let filed = Filed()
        let reads = StartupModelReads(
            models: ids.map { ModelLoadingFixtures.model($0) }, ceiling: ceiling,
            read: { model in
                events.add("read \(model.id) \(priority())")
                gate?.pass(model.id)
                events.add("end \(model.id)")
                return .init(hashes: [model.id: "hash"], fingerprints: [model.id: "files"])
            },
            enter: { id, numbers in filed.file(id, numbers) })
        filed.reads = reads
        return (reads, filed)
    }

    @Test("2, 3: the first read is alone until the weights are in place; each model is read once, one behind the other")
    func oneAfterTheOther() async {
        let (events, gate) = (Events(), Gate(open: ["a"]))
        let (reads, filed) = Self.make(["a", "b", "c"], events, gate: gate)
        reads.begin()
        await reads.waitUntilFirstRead()
        #expect(await reads.loadBegins("a"))
        await aMoment()
        #expect(events.all == ["read a high", "end a"], "\(events.all)")
        #expect(reads.hasNumbers(of: "a") && !reads.hasNumbers(of: "b"))
        for _ in 0 ..< 3 { reads.goOn() }
        #expect(await until { events.has("read b") })
        #expect(events.all.last == "read b low", "beside a load that has its own read behind it")
        await aMoment()
        #expect(!events.has("read c"))
        gate.open("b")
        // Behind the second read, not behind its load.
        #expect(await until { events.has("read c") })
        #expect(await reads.loadBegins("b"))
        #expect(filed.all == nil)
        gate.open("c")
        #expect(await until { filed.all != nil })
        #expect(events.only("read").count == 3, "\(events.all)")
        #expect(filed.all?.hashes.count == 3 && filed.all?.fingerprints.count == 3)
    }

    @Test("2, 3: the loading order begins a read itself, the model it waits for first, at the priority of a load's own check")
    func theOrderBeginsIt() async {
        let events = Events()
        let (reads, filed) = Self.make(["a", "b", "c"], events)
        reads.begin()
        await reads.waitUntilFirstRead()
        // a and b were left out, for example because they don't fit.
        let load = Task { await reads.loadBegins("c") }
        #expect(await until { reads.hasNumbers(of: "c") }, "it doesn't only wait")
        #expect(events.only("read").dropFirst().first == "read c high", "\(events.all)")
        #expect(await until { filed.all != nil })
        reads.stop()
        _ = await load.value
        #expect(events.only("read").count == 3)
    }

    @Test("2: every end of a load begins the next read, at the priority of a load's own check")
    func everyEndBeginsIt() async {
        let events = Events()
        let (reads, _) = Self.make(["a", "b"], events)
        reads.begin()
        await reads.waitUntilFirstRead()
        #expect(await reads.loadBegins("a"))
        reads.loadEnds()
        #expect(await until { reads.hasNumbers(of: "b") })
        #expect(events.only("read b") == ["read b high"], "\(events.all)")
    }

    @Test("2, 3: the ceiling begins the next read if nothing else does, and a signal behind it none")
    func theCeiling() async {
        #expect(StartupModelReads.ceiling == .seconds(10))
        let (events, gate) = (Events(), Gate(open: ["a"]))
        let (reads, filed) = Self.make(["a", "b"], events, gate: gate, ceiling: .milliseconds(400))
        reads.begin()
        await reads.waitUntilFirstRead()
        #expect(await reads.loadBegins("a"))
        #expect(!events.has("read b"))
        #expect(await until { events.has("read b") }, "counted from the end of the first read")
        reads.goOn()
        reads.loadEnds()
        await aMoment()
        #expect(events.only("read b").count == 1)
        gate.open("b")
        #expect(await until { filed.all != nil })
    }

    @Test("2: a timing waits for the read under way and for no other, and the next read waits for the timing")
    func timingAndReadsTakeTurns() async {
        let (events, gate) = (Events(), Gate(open: ["a"]))
        let (reads, filed) = Self.make(["a", "b", "c"], events, gate: gate)
        reads.begin()
        await reads.waitUntilFirstRead()
        #expect(await reads.loadBegins("a"))
        reads.goOn()
        Thread.detachNewThread {
            reads.timingBegins()
            events.add("timing")
        }
        await aMoment()
        #expect(!events.has("timing"), "waits for b")
        gate.open("b")
        #expect(await until { events.has("timing") })
        await aMoment()
        #expect(!events.has("read c"), "c waits for the timing")
        reads.timingEnds()
        #expect(await until { events.has("read c") })
        gate.open("c")
        #expect(await until { filed.all != nil })
    }

    @Test("2: when the ceiling falls into a timing the next read begins behind it", arguments: ["its end", "the load's end"])
    func theCeilingFallsIntoATiming(end: String) async {
        let events = Events()
        let (reads, filed) = Self.make(["a", "b"], events, ceiling: .milliseconds(100))
        reads.begin()
        await reads.waitUntilFirstRead()
        #expect(await reads.loadBegins("a"))
        #expect(await timingBegins(reads))
        try? await Task.sleep(for: .milliseconds(500))
        #expect(!events.has("read b"))
        if end == "its end" { reads.timingEnds() } else { reads.loadEnds() }
        #expect(await until { filed.all != nil })
    }

    @Test("8: once the start only waits for the reads, a timing that hangs holds them up no longer")
    func aTimingThatHangs() async {
        let events = Events()
        let (reads, filed) = Self.make(["a", "b"], events)
        reads.begin()
        await reads.waitUntilFirstRead()
        #expect(await reads.loadBegins("a"))
        #expect(await timingBegins(reads))
        reads.goOn()
        await aMoment()
        #expect(!events.has("read b"))
        reads.goOnBesideTiming()
        #expect(await until { filed.all != nil }, "read all the same")
    }

    @Test("7: a report waits until every model is read, and goes out once; later ones go at once")
    func reportsWait() async {
        let (events, gate) = (Events(), Gate(open: ["a"]))
        let (reads, filed) = Self.make(["a", "b"], events, gate: gate)
        reads.begin()
        await reads.waitUntilFirstRead()
        reads.report { events.add("sent") }
        reads.goOn()
        await aMoment()
        #expect(!events.has("sent"))
        gate.open("b")
        #expect(await until { filed.all != nil })
        #expect(await until { events.has("sent") })
        #expect(events.only("sent").count == 1)
        reads.report { events.add("later") }
        #expect(events.all.last == "later")
    }

    @Test("a stop wakes whoever waits; the read under way isn't entered, and nothing is sent")
    func aStop() async {
        let (events, gate) = (Events(), Gate(open: ["a"]))
        let (reads, filed) = Self.make(["a", "b", "c"], events, gate: gate)
        reads.begin()
        await reads.waitUntilFirstRead()
        reads.report { events.add("sent") }
        let load = Task { await reads.loadBegins("b") }
        #expect(await until { events.has("read b") })
        reads.stop()
        #expect(await !load.value)
        gate.open("b", "c")
        await aMoment()
        #expect(filed.all == nil && !reads.hasNumbers(of: "b"))
        #expect(!events.has("read c") && !events.has("sent"), "\(events.all)")
    }

    @Test("a model this start didn't choose waits for all of them; behind the last load the rest is read")
    func whoWaitsForAll() async {
        let events = Events()
        let (reads, filed) = Self.make(["a", "b", "c"], events)
        reads.begin()
        let load = Task {
            _ = await reads.loadBegins("another")
            events.add("another may load")
        }
        #expect(await until { events.has("another may load") })
        #expect(filed.all?.hashes.count == 3)
        reads.stop()
        _ = await load.value

        let (others, rest) = Self.make(["a", "b", "c"], Events())
        others.begin()
        await others.waitUntilFirstRead()
        let end = Task { await others.readTheRest() }
        #expect(await until { rest.all?.hashes.count == 3 })
        others.stop()
        await end.value
    }

    @Test("off unless all three switches are exactly 1")
    func theSwitch() {
        let keys = [StartupReadOnce.environmentKey, RegistrationRead.environmentKey, StartupModelReads.environmentKey]
        let on = Dictionary(uniqueKeysWithValues: keys.map { ($0, "1") })
        #expect(StartupModelReads.isOn(environment: on))
        #expect(!StartupModelReads.isOn(environment: [:]))
        for key in keys {
            for value in ["", "0", "true", " 1"] {
                #expect(!StartupModelReads.isOn(environment: on.merging([key: value]) { $1 }), "\(key)=\(value)")
            }
        }
    }
}

/// The same in whole starts against a stand-in coordinator.
@Suite("A start that loads model by model", .serialized)
struct ModelByModelTests {
    private static let ids = ["test/one", "test/two", "test/unread"]
    private static let unbindable = LocalInferenceHTTPConfig(host: "192.0.2.1", port: 8001, authToken: "fixture")
    private static let numbers = RegistrationRead.Numbers(
        hashes: ["test/one": String(repeating: "a", count: 64), "test/two": String(repeating: "b", count: 64)],
        fingerprints: ["test/one": "files 1", "test/two": "files 2", "test/unread": "files 3"])

    /// Before the registration is read: by the start command, all in the
    /// service, or model by model.
    enum Way: CaseIterable { case command, service, modelByModel }

    private static func model(_ id: String, _ hash: String? = nil, memoryGb: Double = 1) -> ModelInfo {
        ModelInfo(id: id, modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: memoryGb, weightHash: hash)
    }

    private static func read(_ events: Events, gate: Gate? = nil, modelByModel: Bool = true) -> RegistrationRead {
        RegistrationRead(loadsModelByModel: modelByModel, makeReadOnce: { nil }, read: { model, _ in
            events.add("read \(model.id) \(priority())")
            gate?.pass(model.id)
            return .init(
                hashes: numbers.hashes.filter { $0.key == model.id },
                fingerprints: numbers.fingerprints.filter { $0.key == model.id })
        })
    }

    /// `load` stands in for each load of the start.
    private static func start(
        _ events: Events, way: Way = .modelByModel, gate: Gate? = nil, tooLarge: String? = nil,
        backend: BackendSettings = BackendSettings(startupSelftest: false), localEndpoint: LocalInferenceHTTPConfig? = nil,
        load: @escaping @Sendable (_ loop: ProviderLoop, _ id: String) async throws -> Void = { _, _ in }
    ) async throws -> ServeLoopFixture {
        let isCommand = way == .command
        let fixture = try await ServeLoopFixture.make(
            models: ids.map { model($0, isCommand ? numbers.hashes[$0] : nil, memoryGb: $0 == tooLarge ? 5_000 : 1) },
            backend: backend, modelHashes: isCommand ? numbers.hashes : [:],
            modelHashFingerprints: isCommand ? numbers.fingerprints : [:],
            registrationRead: isCommand ? nil : read(events, gate: gate, modelByModel: way == .modelByModel),
            localEndpoint: localEndpoint)
        let loop = fixture.loop
        await loop.useKernelList(EarlyKernelList { id, _ in
            events.add("list \(id)")
            return KernelWarmup(started: true, free: { events.add("list ended") })
        })
        await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
        await loop.setStartupPreloadLoadOverrideForTesting { id in
            events.add("load \(id)")
            try await load(loop, id)
            events.add("loaded \(id)")
        }
        return fixture
    }

    @Test("the registration, and every number, is that of a start that read first, whichever way it reads")
    func registersAsToday() async throws {
        var frames: [String] = []
        var places: [ProviderLoop.NumberPlaces] = []
        for way in Way.allCases {
            let events = Events()
            let fixture = try await Self.start(events, way: way) { loop, id in
                guard way == .modelByModel, id == "test/one" else { return }
                #expect(events.only("read") == ["read test/one high"], "it loads with the others unread")
                await loop.startupModelReads?.goOn()
                #expect(await until { events.has("read test/two") })
            }
            let task = fixture.start()
            let register = try? await fixture.awaitRegistration()
            let seen = events.all
            let frame = fixture.mock.snapshot().registerFrames.first
            places.append(await fixture.loop.numberPlaces)
            #expect(await fixture.stop(task))
            #expect(register != nil)
            #expect(seen.filter { $0.hasPrefix("loaded") } == Self.ids.map { "loaded \($0)" }, "\(seen)")
            if way == .modelByModel {
                #expect(events.index("load test/one") < events.index("read test/two"))
                for id in Self.ids { #expect(events.index("read \(id)") < events.index("load \(id)")) }
                #expect(seen.contains("read test/two low"))
                #expect(seen.contains("list test/one"))
            }
            let sent = try #require(frame)
            let message = try #require(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
            let models = try #require(message["models"])
            frames.append(String(decoding: try JSONSerialization.data(
                withJSONObject: ["keys": message.keys.sorted(), "models": models], options: .sortedKeys), as: UTF8.self))
        }
        #expect(frames.count == 3 && Set(frames).count == 1)
        #expect(places[0] == places[1] && places[1] == places[2])
        #expect(places[2].live == Self.numbers.hashes && places[2].fingerprints == Self.numbers.fingerprints)
    }

    @Test("the start's own list decides which model is read first, and a chosen model it leaves out is read as well")
    func thePlannedModelFirst() async throws {
        let events = Events()
        let fixture = try await Self.start(
            events, backend: BackendSettings(preloadModels: ["test/two", "test/one"], startupSelftest: false))
        let task = fixture.start()
        let register = try? await fixture.awaitRegistration()
        #expect(register?.models.count == 3)
        #expect(events.only("read").first == "read test/two high", "\(events.all)")
        #expect(events.has("list test/two"))
        #expect(events.only("read test/unread").count == 1 && !events.has("load test/unread"))
        #expect(await fixture.stop(task))
    }

    /// Why the second model's read begins.
    enum Reason: CaseIterable { case signal, damaged, doesNotFit, withoutASignal, hangs }

    @Test("2: whatever happens to the first load the others are read and the start registers", arguments: Reason.allCases)
    func theOthersAreAlwaysRead(reason: Reason) async throws {
        let events = Events()
        let begun = ContinuousClock.now
        let fixture = try await Self.start(events, tooLarge: reason == .doesNotFit ? "test/one" : nil) { loop, id in
            guard id == "test/one" else { return }
            switch reason {
            case .signal: await loop.startupModelReads?.goOn()
            case .damaged: throw InferenceError.modelLoadFailed("damaged")
            case .doesNotFit, .withoutASignal: return
            case .hangs: #expect(await until { events.has("read test/two") })
            }
        }
        let task = fixture.start()
        let register = try? await fixture.awaitRegistration()
        #expect(register?.models.count == 3)
        #expect(events.only("read").count == 3, "\(events.all)")
        #expect(events.has("load test/one") == (reason != .doesNotFit))
        #expect(events.has("loaded test/one") == (reason != .doesNotFit && reason != .damaged))
        #expect(events.has("loaded test/two"))
        if reason == .damaged || reason == .doesNotFit || reason == .withoutASignal {
            #expect(events.all.contains("read test/two high"), "nobody else loads: \(events.all)")
        }
        if reason == .hangs { #expect(ContinuousClock.now - begun >= StartupModelReads.ceiling) }
        #expect(await fixture.stop(task))
    }

    @Test("5, 6: until all are read no local API opens and no other model loads; when it opens, reads are ordinary ones again")
    func theLocalAPIOpensOnceAllAreRead() async throws {
        let (events, gate) = (Events(), Gate(open: ["test/one", "test/unread"]))
        let fixture = try await Self.start(events, gate: gate, localEndpoint: Self.unbindable) { loop, id in
            guard id == "test/one" else { return }
            await loop.startupModelReads?.goOn()
            #expect(await until { events.has("opened") })
        }
        let loop = fixture.loop
        await loop.setStartupReadingForTesting(StartupWeightReading(
            environment: [StartupWeightReading.manyReadersKey: "1", StartupWeightReading.earlyReadKey: "0"],
            setManyReaders: { events.add("readers \($0 ? "many" : "usual")") }))
        let task = fixture.start()
        #expect(await until { events.has("read test/two") }, "without the switch for the early read")
        #expect(await loop.localServerTask == nil)
        #expect(await loop.coordinatorClient == nil)
        #expect(DaemonStateFile.read(from: fixture.stateFile)?.localAPIStarting == true)
        #expect(events.only("readers") == ["readers many"], "nobody can be served: \(events.all)")
        try await loop.requireRegistrationNumbers(for: "test/one")
        var refusal = "none"
        do { try await loop.ensureModelLoaded(modelId: "test/two") } catch { refusal = "\(error)" }
        #expect(refusal.contains("still checking its model files"), "\(refusal)")

        gate.open("test/two")
        #expect(await until { await loop.localServerTask != nil }, "while the first model still loads")
        #expect(!events.has("loaded test/one"))
        #expect(await until { events.all.last == "readers usual" })
        events.add("opened")
        #expect(try await fixture.awaitRegistration().models.count == 3)
        #expect(events.only("readers many").count == 1, "\(events.all)")
        #expect(await fixture.stop(task))
    }

    @Test("a stop between two models: nothing more is entered, no local API opens and nothing registers")
    func aStopBetweenTwoModels() async throws {
        let (events, gate) = (Events(), Gate(open: ["test/one", "test/unread"]))
        let fixture = try await Self.start(events, gate: gate, localEndpoint: Self.unbindable)
        let loop = fixture.loop
        let task = fixture.start()
        #expect(await until { events.has("read test/two") })
        let stopped = ContinuousClock.now
        #expect(await fixture.stop(task))
        #expect(ContinuousClock.now - stopped < .seconds(20))
        gate.open("test/two")
        await aMoment()
        #expect(await loop.localServerTask == nil)
        #expect(await !loop.hasRegistrationNumbers)
        #expect(await loop.numberPlaces.live.keys.sorted() == ["test/one"])
        #expect(!events.has("load test/two") && !events.has("read test/unread"), "\(events.all)")
        #expect(fixture.mock.snapshot().registerFrames.isEmpty)
    }

    @Test("8: the time for the loads runs out in a read, or in a timing that hangs: first every number, then the registration",
          arguments: [false, true])
    func theTimeRunsOut(timing: Bool) async throws {
        let (events, gate) = (Events(), Gate(open: timing ? Set(Self.ids) : ["test/one", "test/unread"]))
        let fixture = try await Self.start(
            events, gate: gate, backend: BackendSettings(startupPreloadTimeoutSecs: 1, startupSelftest: false)
        ) { loop, id in
            guard id == "test/one" else { return }
            let reads = await loop.startupModelReads
            if timing { #expect(await timingBegins(reads)) } else { reads?.goOn() }
            #expect(await until(.seconds(60)) { events.has("registered") })
        }
        let task = fixture.start()
        if !timing {
            #expect(await until { events.has("read test/two") })
            try await Task.sleep(for: .seconds(2))
            #expect(fixture.mock.snapshot().registerFrames.isEmpty, "the second number is missing")
            gate.open("test/two")
        }
        let register = try? await fixture.awaitRegistration()
        #expect(register?.models.count == 3, "it registers")
        #expect(await fixture.loop.registrationNumbers == Self.numbers)
        #expect(!events.has("loaded test/one"))
        events.add("registered")
        #expect(await fixture.stop(task))
    }

    @Test("7: a failed self-test of the first model is reported once all are read")
    func theReportOfTheSelfTestWaits() async throws {
        let (events, gate) = (Events(), Gate(open: ["test/one", "test/unread"]))
        let fixture = try await Self.start(events, gate: gate, backend: BackendSettings()) { loop, id in
            if id == "test/one" { await loop.startupModelReads?.goOn() }
        }
        let loop = fixture.loop
        await loop.setStartupSelfTestOverrideForTesting { id in
            events.add("self-test \(id)")
            if id == "test/one" { throw InferenceError.generationFailed("nothing came") }
            return .zero
        }
        let task = fixture.start()
        #expect(await until { await loop.startupModelReads?.heldReportsForTesting == 1 }, "held back")
        #expect(events.has("self-test test/one"))
        gate.open("test/two")
        #expect(try await fixture.awaitRegistration().models.count == 3)
        #expect(await loop.startupModelReads?.heldReportsForTesting == 0, "sent")
        #expect(await fixture.stop(task))
    }

    @Test("where there is nothing to gain, or a load has its own check, every model is read before the first one loads")
    func whereItStaysOff() async throws {
        let one = Self.model("test/one"), two = Self.model("test/two")
        let mimo = ModelInfo(id: "test/mimo", modelType: "mimo_v2", sizeBytes: 1, estimatedMemoryGb: 1)
        let cases: [(what: String, models: [ModelInfo], preload: Bool, modelByModel: Bool, held: Bool, isOn: Bool)] = [
            ("two models", [one, two], true, true, false, true),
            ("one model", [one], true, true, false, false),
            ("a model with its own load", [one, mimo], true, true, false, false),
            ("no preload", [one, two], false, true, false, false),
            ("switch off", [one, two], true, false, false, false),
            ("an add-on hold", [one, two], true, true, true, false),
        ]
        for one in cases {
            let read = Self.read(Events(), modelByModel: one.modelByModel)
            let fixture = try await ServeLoopFixture.make(
                models: one.models, backend: BackendSettings(startupPreload: one.preload), registrationRead: read)
            if one.held { await fixture.loop.beginServingDrain(owner: .addonHold) }
            let reads = await fixture.loop.modelReads(of: read)
            #expect((reads != nil) == one.isOn, "\(one.what)")
            await fixture.stop(Task {})
        }
    }

    // MARK: - Models on the disk

    private struct OnDisk {
        let sandbox: ModelLoadingSandbox
        let loop: ProviderLoop
        let own: Events
    }

    private static let onDisk = ["test/one", "test/two"]

    /// A start with two models of real files. `unlisted` has no manifest in the
    /// catalog, and `edit` runs right before the read of a model and once more
    /// behind it.
    private static func startOnDisk(
        modelByModel: Bool = true, unlisted: String? = nil, damaged: String? = nil,
        edit: @escaping @Sendable (_ id: String, _ snapshot: URL, _ isBehind: Bool) throws -> Void = { _, _, _ in }
    ) async throws -> OnDisk {
        let sandbox = try ModelLoadingSandbox()
        var (found, manifests): ([String: URL], [ModelManifest]) = ([:], [])
        for id in onDisk {
            let snapshot = try sandbox.makeSnapshot(String(id.dropFirst("test/".count)))
            if id != unlisted { manifests.append(try ModelLoadingFixtures.catalogManifest(modelID: id, snapshot: snapshot)) }
            let weights = snapshot.appendingPathComponent("model.safetensors")
            if id == damaged { try Data("other bytes".utf8).write(to: weights) }
            // Only what is on the disk can leave the file cache for a second read.
            try FileHandle(forWritingTo: weights).synchronize()
            found[id] = snapshot
        }
        let (snapshots, own) = (found, Events())
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0/ignored", hardware: ModelLoadingFixtures.defaultHardware,
                models: onDisk.map { ModelLoadingFixtures.model($0) },
                config: ProviderConfig(
                    provider: ProviderSettings(name: "model-by-model-test", memoryReserveGB: 1),
                    backend: BackendSettings(startupSelftest: false)),
                registrationRead: RegistrationRead(
                    loadsModelByModel: modelByModel, makeReadOnce: { StartupReadOnce(mode: .fast) },
                    read: { model, readOnce in
                        guard let snapshot = snapshots[model.id] else { return .init() }
                        do { try edit(model.id, snapshot, false) } catch { Issue.record(error) }
                        let hash = readOnce?.computeHash(snapshotDir: snapshot, modelID: model.id)
                        do { try edit(model.id, snapshot, true) } catch { Issue.record(error) }
                        return .init(hashes: hash.map { [model.id: $0] } ?? [:])
                    })),
            attestationSigner: nil)
        await loop.setSpecDecFunnelForTesting(
            SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: ManifestCatalog(manifests: manifests)))
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        await loop.setDaemonStateFileForTesting(sandbox.daemonStateFile)
        await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
        await loop.setLoadWeightReaderForTesting { directory, id in
            own.add("full \(id)")
            return VerifiedWeightFiles.read(snapshotDir: directory)
        }
        await loop.setStartupPreloadLoadOverrideForTesting { id in
            own.add("load \(id)")
            if id == "test/one" { await loop.startupModelReads?.goOn() }
            guard let snapshot = snapshots[id] else { throw InferenceError.noModelLoaded }
            _ = try await loop.readWeightsForLoad(modelId: id, modelPath: snapshot)
            own.add("loaded \(id)")
        }
        return OnDisk(sandbox: sandbox, loop: loop, own: own)
    }

    private static func run(_ start: OnDisk) async {
        #expect(await start.loop.readForRegistration())
        #expect(await start.loop.runStartupPreloadGateForTesting() == .warm)
        #expect(await start.loop.hasRegistrationNumbers)
        for id in onDisk { await start.loop.dropVerifiedWeights(id) }
        start.sandbox.remove()
    }

    @Test("1: the second model's read is never compared with itself: without a manifest it is read in full once more")
    func anUnlistedSecondModelIsReadTwice() async throws {
        let listed = try await Self.startOnDisk()
        await Self.run(listed)
        #expect(listed.own.only("full").isEmpty, "one read each: \(listed.own.all)")
        #expect(listed.own.only("loaded").count == 2)

        let unlisted = try await Self.startOnDisk(unlisted: "test/two")
        await Self.run(unlisted)
        #expect(unlisted.own.only("full") == ["full test/two"])
        #expect(unlisted.own.only("loaded").count == 2)

        // Its first read got other bytes than the file has.
        let wrong = try await Self.startOnDisk(unlisted: "test/two") { id, snapshot, isBehind in
            guard id == "test/two" else { return }
            let (file, kept) = (snapshot.appendingPathComponent("model.safetensors"), snapshot.appendingPathExtension("kept"))
            if isBehind {
                try Data(contentsOf: kept).write(to: file)
                try FileHandle(forWritingTo: file).synchronize()
            } else {
                try Data(contentsOf: file).write(to: kept)
                try Data("one wrong byte".utf8).write(to: file)
            }
        }
        await Self.run(wrong)
        #expect(wrong.own.only("loaded") == ["loaded test/one"], "\(wrong.own.all)")
    }

    @Test("a damaged model is refused as in a start that read first, and only that one, whichever comes first",
          arguments: ["test/one", "test/two"])
    func onlyTheDamagedModelIsRefused(damaged: String) async throws {
        var (refusals, numbers): ([String], [[String: String]]) = ([], [])
        for modelByModel in [false, true] {
            let start = try await Self.startOnDisk(modelByModel: modelByModel, damaged: damaged)
            await Self.run(start)
            let sound = damaged == "test/one" ? "test/two" : "test/one"
            #expect(start.own.only("load ").count == 2)
            #expect(start.own.only("loaded") == ["loaded \(sound)"], "\(start.own.all)")
            refusals.append(await start.loop.modelLoadingLastLoadError()?.message ?? "none")
            numbers.append(await start.loop.numberPlaces.live)
        }
        #expect(refusals[0].contains(damaged) && refusals[0] == refusals[1], "\(refusals)")
        #expect(numbers[0].count == 2 && numbers[0] == numbers[1], "its wrong number is registered as before")
    }

    @Test("a model's timing of its kernels is told to the reads, at its beginning and behind the call it ends with")
    func theTimingIsTold() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/ProviderCore/ProviderLoop+ModelLoading.swift"),
            encoding: .utf8)
        var rest = source[...]
        for step in [
            "willTimeKernels: {", "startupModelReads?.timingBegins()", "kernelWarmup.waitUntilCompiled()",
            "ModelContainerLoading.loadServingContainer(", "startupModelReads?.timingEnds()", "confirmStartupRead(",
        ] {
            let found = try #require(rest.range(of: step), "\(step)")
            rest = rest[found.upperBound...]
        }
    }
}

extension TinyModelLoadTests {
    /// The same through the real loader, with a tiny model.
    @Suite("Model by model through the real loader")
    struct ModelByModelCases {
        @Test("4: the next read begins once a load has its weights in place, whatever the switch for the early read says")
        func theSignalOfARealLoad() async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 47)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }
            try await checkpoint.withModelCache {
                let snapshot = try checkpoint.resolvedSnapshot()
                let info = try checkpoint.scannedModelInfo()
                let events = Events()
                let loop = try await ModelLoadingFixtures.makeLoop(
                    sandbox: sandbox, models: [info],
                    beforeModelLoad: { _ in
                        await aMoment()
                        events.add("before the weights")
                    })
                try await ModelLoadingFixtures.publishCatalogManifests([checkpoint.modelID: snapshot], on: loop)
                await loop.setStartupReadingForTesting(StartupWeightReading(
                    environment: [StartupWeightReading.earlyReadKey: "0"], setManyReaders: { _ in }))
                let reads = StartupModelReads(
                    models: [info, ModelLoadingFixtures.model("test/next")], ceiling: .seconds(600),
                    read: { model in
                        events.add("read \(model.id)")
                        return .init()
                    },
                    enter: { [weak loop] id, numbers in _ = await loop?.startupModelReads?.entered(id, numbers) })
                await loop.useModelReads(reads)
                reads.begin()
                await reads.waitUntilFirstRead()
                try await loop.ensureModelLoaded(modelId: checkpoint.modelID)
                #expect(await until { events.has("read test/next") })
                #expect(events.all == ["read \(checkpoint.modelID)", "before the weights", "read test/next"], "\(events.all)")
                #expect(await loop.unloadModel(checkpoint.modelID))
            }
        }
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

    fileprivate func useKernelList(_ list: EarlyKernelList) { earlyKernelList = list }
    fileprivate func useModelReads(_ reads: StartupModelReads) { startupModelReads = reads }
}
