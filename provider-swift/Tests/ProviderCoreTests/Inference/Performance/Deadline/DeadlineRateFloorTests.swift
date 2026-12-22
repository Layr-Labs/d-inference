// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DeadlineRateFloor`: the contended fallback's rate is lifted by `contended_size`
/// (the same-size contended cell), `floor` (this Mac's own reference) or `fleet_floor` (the
/// shipped per-chip reference). Every lift only RAISES an existing fresh
/// contended rate; off is 0.10.24 exactly. Synthetic observations, the scripted
/// engine of ContendedPrefillAdmissionTests, injected references; no model or GPU.
@Suite("Deadline rate floor", .serialized)
struct DeadlineRateFloorTests {
    /// The measured case: refusals priced at a median 51.6 tok/s; accepts at 2,228.6.
    static let accepted = 2_228.6
    static let collapsed = 51.6
    static let medianRefusalPrompt = 2_178
    // A different size band that can still lower the aggregate under the short-prompt filter.
    static let smallerBandPrompt = ShortColdPrefillFilter.minimumLoweringPromptTokens
    static let artifact = "a3b-artifact-sha256"
    static let hardware = HardwareInfo(machineModel: "Mac16,9", chipName: "Apple M5 Ultra",
        chipFamily: .m5, chipTier: .ultra, memoryGb: 256, memoryAvailableGb: 252,
        cpuCores: CpuCores(total: 32, performance: 24, efficiency: 8), gpuCores: 80,
        memoryBandwidthGbs: 1_092)

    private static func model(_ name: String) -> String { "qwen4-floor-\(name)" }

    private func makeBridge(model: String, floor: Bool, context: DeadlineRateFloor.Context,
        artifact: String? = Self.artifact) async -> EngineV2Bridge {
        let bridge = EngineV2Bridge(engine: PrefillScriptEngine(), modelId: model,
            tokenizer: TokenizerHandle(PrefillStubTokenizer()), eosTokenIds: [],
            promptWorkIdentity: artifact.map { PromptWorkIdentity(modelArtifactHash: $0, promptContractID: "test") },
            prefillDeadlineMode: .enforce, calibrationPosturePermitsWork: { true },
            admissionFixes: true, contendedPrefillAdmission: true, deadlineRateFloor: floor)
        await bridge.useRateFloorContextForTest(context)
        return bridge
    }

    private func context(_ store: PrefillReferenceStore? = PrefillReferenceStore(url: nil),
        fleet: [DeadlineRateFloor.FleetEntry] = []) -> DeadlineRateFloor.Context {
        .init(store: store, hardware: Self.hardware, fleet: fleet)
    }

    private func identity(_ model: String) -> DeadlineRateFloor.Identity {
        DeadlineRateFloor.Identity(modelID: model, artifact: Self.artifact, kvBackend: "contiguous",
            hardware: Self.hardware)!
    }

    private func fleetEntry(_ model: String, p10: Double, macs: Int = 7) -> DeadlineRateFloor.FleetEntry {
        .init(modelID: model, artifactSHA256: Self.artifact, chipFamily: "M5", chipTier: "Ultra",
            gpuCores: 80, p10IsolatedPrefillTps: p10, macCount: macs)
    }

    private func observation(_ phase: String, tps: Double, prompt: Int = 512,
        at: ContinuousClock.Instant = .now, contended: Bool) -> EngineRateObservation {
        EngineRateObservation(phase: phase, tps: tps, prompt: prompt, context: prompt, cache: "cold",
            overlap: .init(contended: contended, peakRequests: contended ? 4 : 1), at: at,
            postureEpoch: nil, aggregate: true)
    }

    /// A prefill-only projection, as the engine prices one with no queue or
    /// decode: refused when prompt ÷ rate exceeds the time left; no rate = admitted.
    private func admits(prompt: Int, rate: Double?, remainingSeconds: Double) -> Bool {
        guard let rate else { return true }
        return Double(prompt) / rate <= remainingSeconds
    }

    /// A slot that has measured `reference` alone (as calibration or as a plain
    /// isolated sample) and is then unloaded.
    private func measureAlone(model: String, reference: Double, calibration: Bool,
        context: DeadlineRateFloor.Context) async {
        let first = await makeBridge(model: model, floor: true, context: context)
        await first.applyRateObservation(observation("isolated_prefill", tps: reference, contended: false),
            requestID: "alone", calibration: calibration)
        await first.shutdown()
    }

    /// The model loads again beside a busy co-host: no isolated rate, no anchor,
    /// a fresh contended rate (if any) from a short prompt.
    private func reloadedBusySlot(model: String, floor: Bool, context: DeadlineRateFloor.Context,
        contended: Double?, sameBand: Double? = nil) async -> EngineV2Bridge {
        let bridge = await makeBridge(model: model, floor: floor, context: context)
        if let sameBand {
            for id in ["band-1", "band-2"] {
                await bridge.applyRateObservation(observation("contended_prefill", tps: sameBand, prompt: 2_000,
                    contended: true), requestID: id, calibration: false)
            }
        }
        if let contended {
            await bridge.applyRateObservation(observation("contended_prefill", tps: contended, prompt: Self.smallerBandPrompt,
                contended: true), requestID: "burst", calibration: false)
        }
        await bridge.markBusyForRateFloorTest()
        return bridge
    }

    // MARK: (1)–(7) behaviour

    @Test("(1) co-hosted re-load, the measured shape: refused today, admitted under the floor")
    func coHostedReloadIsLifted() async {
        for calibration in [true, false] {
            let model = Self.model("cohosted-\(calibration)")
            let ctx = context()
            await measureAlone(model: model, reference: Self.accepted, calibration: calibration, context: ctx)

            let off = await reloadedBusySlot(model: model, floor: false, context: ctx, contended: Self.collapsed)
            let today = await off.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
            #expect(today.rate == Self.collapsed && today.source == .contended)
            #expect(!admits(prompt: Self.medianRefusalPrompt, rate: today.rate, remainingSeconds: 10.1))
            await off.shutdown()

            let on = await reloadedBusySlot(model: model, floor: true, context: ctx, contended: Self.collapsed)
            let lifted = await on.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
            #expect(lifted.rate == Self.accepted * DeadlineRateFloor.fraction, "anchor \(calibration)")
            #expect(lifted.source == .floor)
            #expect(admits(prompt: Self.medianRefusalPrompt, rate: lifted.rate, remainingSeconds: 10.1), "≈7.8 s")
            await on.shutdown()
        }
    }

    @Test("(2) a restart keeps the own reference; with neither reference admission is 0.10.24's")
    func restartBesideABusyModel() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rate-floor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(PrefillReferenceStore.fileName)
        let model = Self.model("restart")
        await measureAlone(model: model, reference: Self.accepted, calibration: true,
            context: context(PrefillReferenceStore(url: url)))

        // A new process: a new store over the same file.
        let restarted = await reloadedBusySlot(model: model, floor: true,
            context: context(PrefillReferenceStore(url: url)), contended: Self.collapsed)
        let lifted = await restarted.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(lifted.rate == Self.accepted * DeadlineRateFloor.fraction && lifted.source == .floor)
        await restarted.shutdown()

        let empty = await reloadedBusySlot(model: Self.model("restart-empty"), floor: true,
            context: context(), contended: Self.collapsed)
        let today = await empty.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(today.rate == Self.collapsed && today.source == .contended)
        await empty.shutdown()
    }

    @Test("(3) real contention above the floor decides, and the deadline still binds")
    func realContentionDecides() async {
        let model = Self.model("real")
        let ctx = context()
        await measureAlone(model: model, reference: Self.accepted, calibration: true, context: ctx)
        let bridge = await reloadedBusySlot(model: model, floor: true, context: ctx, contended: 300)
        let result = await bridge.rateFloorTestAdmission(prompt: 30_000, remainingMs: 39_000)
        #expect(result.rate == 300 && result.source == .contended)
        #expect(!admits(prompt: 30_000, rate: result.rate, remainingSeconds: 39), "100 s: refused")
        await bridge.shutdown()
    }

    @Test("(4) a truly slow Mac: its own low reference keeps its floor low")
    func aTrulySlowMacIsStillRefused() async {
        let model = Self.model("slow")
        let ctx = context()
        await measureAlone(model: model, reference: 400, calibration: true, context: ctx)
        let floor = 400 * DeadlineRateFloor.fraction
        let bridge = await reloadedBusySlot(model: model, floor: true, context: ctx, contended: floor * 0.8)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == floor && result.source == .floor)
        #expect(!admits(prompt: Self.medianRefusalPrompt, rate: result.rate, remainingSeconds: 10.1), "≥43.6 s")
        await bridge.shutdown()
    }

    @Test("(5) no reference and no same-size cell: 0.10.24's rate and source")
    func noReferenceIsUnchanged() async {
        let bridge = await reloadedBusySlot(model: Self.model("none"), floor: true, context: context(),
            contended: Self.collapsed)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == Self.collapsed && result.source == .contended)
        await bridge.shutdown()
    }

    @Test("(6) isolated evidence decides as before; the fallback is never reached")
    func isolatedEvidenceIsUnchanged() async {
        for floor in [false, true] {
            let model = Self.model("isolated-\(floor)")
            let ctx = context()
            ctx.store?.remember(Self.accepted * 4, for: identity(model))
            let bridge = await makeBridge(model: model, floor: floor, context: ctx)
            await bridge.applyRateObservation(observation("isolated_prefill", tps: 2_000, contended: false),
                requestID: "alone", calibration: false)
            await bridge.applyRateObservation(observation("contended_prefill", tps: 40, contended: true),
                requestID: "burst", calibration: false)
            await bridge.markBusyForRateFloorTest()
            let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
            #expect(result.rate == 2_000 && result.source == .isolatedAverage, "floor \(floor)")
            await bridge.shutdown()
        }
    }

    @Test("(7) an idle Mac stays unprojected, floor or not")
    func idleStaysUnprojected() async {
        let model = Self.model("idle")
        let ctx = context(fleet: [fleetEntry(model, p10: 3_000)])
        ctx.store?.remember(Self.accepted, for: identity(model))
        let bridge = await makeBridge(model: model, floor: true, context: ctx)
        await bridge.applyRateObservation(observation("contended_prefill", tps: Self.collapsed, contended: true),
            requestID: "earlier", calibration: false)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == nil && result.source == .unavailable, "idle: prefills alone and measures")
        await bridge.shutdown()
    }

    // MARK: (8)–(13) the switch, the key, the memory

    @Test("(8) off = 0.10.24 over the full grid: same rate, same source, same decision")
    func offReproducesTodayEverywhere() async {
        var index = 0
        for reference in [nil, 400.0, Self.accepted] {
            for fleet in [false, true] {
                for contended in [nil, 40.0, Self.collapsed, 300.0] {
                    for sameBand in [nil, 800.0] where contended != nil || sameBand == nil {
                        for prompt in [300, Self.medianRefusalPrompt, 30_000] {
                            index += 1
                            let model = Self.model("grid-\(index)")
                            let ctx = context(fleet: fleet ? [fleetEntry(model, p10: 3_000)] : [])
                            if let reference { ctx.store?.remember(reference, for: identity(model)) }
                            let off = await reloadedBusySlot(model: model, floor: false, context: ctx,
                                contended: contended, sameBand: sameBand)
                            // 0.10.24 prices a busy, unmeasured slot at the fresh contended aggregate.
                            let today = await off.rateFloorTestContendedAggregate()
                            let result = await off.rateFloorTestAdmission(prompt: prompt)
                            let label = "\(String(describing: reference)) \(fleet) \(String(describing: contended)) "
                                + "\(String(describing: sameBand)) \(prompt)"
                            #expect(result.rate == today, "\(label)")
                            let todaySource: DeadlinePrefillRateSource = today == nil ? .unavailable : .contended
                            #expect(result.source == todaySource, "\(label)")
                            await off.shutdown()
                        }
                    }
                }
            }
        }
    }

    @Test("(8b) off reads and writes no reference file")
    func offTouchesNoFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rate-floor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(PrefillReferenceStore.fileName)
        let model = Self.model("off-io")
        let off = await makeBridge(model: model, floor: false, context: context(PrefillReferenceStore(url: url)))
        await off.applyRateObservation(observation("isolated_prefill", tps: Self.accepted, contended: false),
            requestID: "alone", calibration: true)
        #expect(!FileManager.default.fileExists(atPath: url.path), "off: nothing written")
        await off.shutdown()

        // A valid file with a reference: off never uses it, and leaves it byte-identical.
        let writer = PrefillReferenceStore(url: url)
        writer.remember(Self.accepted, for: identity(model))
        let before = try Data(contentsOf: url)
        let reloaded = await reloadedBusySlot(model: model, floor: false,
            context: context(PrefillReferenceStore(url: url)), contended: Self.collapsed)
        let result = await reloaded.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == Self.collapsed && result.source == .contended)
        await reloaded.shutdown()
        #expect(try Data(contentsOf: url) == before)
    }

    @Test("(9) the switch: default on; only explicit words change it; an invalid value keeps the default")
    func theSwitch() {
        let key = DeadlineRateFloor.environmentKey
        #expect(key == "DARKBLOOM_TTFT_RATE_FLOOR")
        #expect(DeadlineRateFloor.defaultEnabled)
        // One eighth now; a fleet read may only lower it before the canary.
        #expect(DeadlineRateFloor.fraction > 0 && DeadlineRateFloor.fraction <= 0.125)
        func parsed(_ environment: [String: String]) -> [Bool] {
            let result = DeadlineRateFloor.parse(environment: environment)
            return [result.enabled, result.invalid]
        }
        #expect(parsed([:]) == [true, false])
        #expect(parsed([key: " "]) == [true, false])
        for on in ["1", "true", "YES", " on "] { #expect(parsed([key: on]) == [true, false], "\(on)") }
        for off in ["0", "false", " OFF ", "no\n"] { #expect(parsed([key: off]) == [false, false], "\(off)") }
        for bad in ["2", "maybe", "x' OR 1=1 --"] {
            #expect(parsed([key: bad]) == [DeadlineRateFloor.defaultEnabled, true])
            #expect(DeadlineRateFloor.resolve(environment: [key: bad]) == DeadlineRateFloor.defaultEnabled)
        }
        #expect(DeadlineRateFloor.resolve(environment: [key: "0"]) == false)
    }

    @Test("(10) the key never crosses model, artifact, backend or chip; no provider version in it")
    func theKey() throws {
        let store = PrefillReferenceStore(url: nil)
        let base = DeadlineRateFloor.Identity(modelID: "m", artifact: "h1", kvBackend: "paged",
            chipName: "Apple M5 Ultra", gpuCores: 80, memoryGb: 256)
        store.remember(Self.accepted, for: base)
        #expect(store.reference(for: base) == Self.accepted)
        for other in [
            DeadlineRateFloor.Identity(modelID: "other", artifact: "h1", kvBackend: "paged",
                chipName: "Apple M5 Ultra", gpuCores: 80, memoryGb: 256),
            DeadlineRateFloor.Identity(modelID: "m", artifact: "h2", kvBackend: "paged",
                chipName: "Apple M5 Ultra", gpuCores: 80, memoryGb: 256),
            DeadlineRateFloor.Identity(modelID: "m", artifact: "h1", kvBackend: "contiguous",
                chipName: "Apple M5 Ultra", gpuCores: 80, memoryGb: 256),
            DeadlineRateFloor.Identity(modelID: "m", artifact: "h1", kvBackend: "paged",
                chipName: "Apple M5 Max", gpuCores: 40, memoryGb: 128),
        ] {
            #expect(store.reference(for: other) == nil)
        }
        #expect(DeadlineRateFloor.Identity(modelID: "m", artifact: nil, kvBackend: "paged", hardware: Self.hardware) == nil)
        #expect(DeadlineRateFloor.Identity(modelID: "m", artifact: "h1", kvBackend: "paged", hardware: nil) == nil)
        let json = try #require(String(data: JSONEncoder().encode(base), encoding: .utf8))
        #expect(!json.contains("version"), "an update keeps the reference: \(json)")
    }

    @Test("(11) a lift never creates a rate: no fresh contended rate, no price")
    func theFloorNeverCreatesARate() async {
        let model = Self.model("create")
        let ctx = context(fleet: [fleetEntry(model, p10: 3_000)])
        ctx.store?.remember(Self.accepted, for: identity(model))

        let none = await reloadedBusySlot(model: model, floor: true, context: ctx, contended: nil)
        let a = await none.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(a.rate == nil && a.source == .unavailable)
        await none.shutdown()

        let stale = await makeBridge(model: model, floor: true, context: ctx)
        for id in ["old-1", "old-2"] {
            await stale.applyRateObservation(observation("contended_prefill", tps: 800, prompt: 2_000,
                at: .now - EnginePerformanceMeasurements.freshness - .seconds(10), contended: true),
                requestID: id, calibration: false)
        }
        await stale.markBusyForRateFloorTest()
        let b = await stale.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(b.rate == nil && b.source == .unavailable, "a stale contended rate is not lifted into one")
        await stale.shutdown()

        #expect(DeadlineRateFloor.lift(contended: .nan, sameBand: 800, ownReference: Self.accepted,
            fleetReference: 3_000)?.rate == nil)
        #expect(DeadlineRateFloor.lift(contended: 0, sameBand: 800, ownReference: Self.accepted,
            fleetReference: 3_000)?.rate == nil)
        // The pure rule: lifted below, kept at or above, never above a reference.
        #expect(DeadlineRateFloor.lift(contended: 10, sameBand: nil, ownReference: 800, fleetReference: nil)?.rate == 100)
        #expect(DeadlineRateFloor.lift(contended: 100, sameBand: nil, ownReference: 800, fleetReference: nil)?.rate == nil)
        #expect(DeadlineRateFloor.lift(contended: 10, sameBand: nil, ownReference: .nan, fleetReference: nil)?.rate == nil)
        #expect(DeadlineRateFloor.lift(contended: 10, sameBand: .infinity, ownReference: nil, fleetReference: nil)?.rate == nil)
    }

    @Test("(12) the reference file: owner-only, atomic, bounded; corrupt, oversized, expired or linked = no reference")
    func theReferenceFile() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("rate-floor-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        let url = directory.appendingPathComponent(PrefillReferenceStore.fileName)
        let key = identity(Self.model("file"))

        let store = PrefillReferenceStore(url: url)
        store.remember(Self.accepted, for: key)
        let mode = try #require(fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600, "owner-only")
        #expect(PrefillReferenceStore(url: url).reference(for: key) == Self.accepted, "read back")
        let leftovers = try fm.contentsOfDirectory(atPath: directory.path).filter { $0 != PrefillReferenceStore.fileName }
        #expect(leftovers.isEmpty, "no temporary file left: \(leftovers)")
        #expect(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("prompt"))

        // Bounded: the newest `maximumEntries` are kept.
        let bounded = BoundedClockStore(start: Date(timeIntervalSince1970: 1_800_000_000))
        for index in 0..<(PrefillReferenceStore.maximumEntries + 5) {
            bounded.store.remember(1_000 + Double(index), for: identity(Self.model("bound-\(index)")))
            bounded.advance(1)
        }
        #expect(bounded.store.reference(for: identity(Self.model("bound-0"))) == nil, "the oldest dropped")
        #expect(bounded.store.reference(for: identity(Self.model("bound-\(PrefillReferenceStore.maximumEntries + 4)")))
            != nil)

        // Corrupt: no reference, nothing thrown.
        try Data("{not json".utf8).write(to: url)
        #expect(PrefillReferenceStore(url: url).reference(for: key) == nil)

        // Oversized: ignored before decoding.
        try Data(repeating: 0x20, count: PrefillReferenceStore.maximumFileBytes + 1).write(to: url)
        #expect(PrefillReferenceStore(url: url).reference(for: key) == nil)

        // A crash between create and rename: an old temporary is removed on load,
        // a young one (a write in progress) is kept, other names are untouched.
        let stale = directory.appendingPathComponent(".\(PrefillReferenceStore.fileName).\(UUID().uuidString)")
        let young = directory.appendingPathComponent(".\(PrefillReferenceStore.fileName).\(UUID().uuidString)")
        let unrelated = directory.appendingPathComponent(".other.\(UUID().uuidString)")
        for file in [stale, young, unrelated] { try Data("x".utf8).write(to: file) }
        let old = Date().addingTimeInterval(-PrefillReferenceStore.staleTemporaryAge - 60)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: unrelated.path)
        _ = PrefillReferenceStore(url: url).reference(for: key)
        #expect(!fm.fileExists(atPath: stale.path))
        #expect(fm.fileExists(atPath: young.path) && fm.fileExists(atPath: unrelated.path))
        try fm.removeItem(at: young)
        try fm.removeItem(at: unrelated)

        // Expired: older than `maximumAge`.
        try? fm.removeItem(at: url)
        let writer = BoundedClockStore(start: Date(), url: url)
        writer.store.remember(Self.accepted, for: key)
        #expect(BoundedClockStore(start: Date(), url: url).store.reference(for: key) == Self.accepted)
        let later = BoundedClockStore(start: Date().addingTimeInterval(PrefillReferenceStore.maximumAge + 60), url: url)
        #expect(later.store.reference(for: key) == nil, "expired")

        // A symbolic link is neither followed nor replaced.
        let target = directory.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try? fm.removeItem(at: url)
        try fm.createSymbolicLink(at: url, withDestinationURL: target)
        let linked = PrefillReferenceStore(url: url)
        #expect(linked.reference(for: key) == nil)
        linked.remember(Self.accepted, for: key)
        #expect(try Data(contentsOf: target) == Data("{}".utf8), "the link's target is untouched")
        #expect(try fm.destinationOfSymbolicLink(atPath: url.path) == target.path)
    }

    @Test("(12b) a link put at the file's path after a good read is never read through")
    func theReferenceFileLinkAfterARead() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("rate-floor-\(UUID().uuidString)",
            isDirectory: true)
        defer { try? fm.removeItem(at: directory) }
        let url = directory.appendingPathComponent(PrefillReferenceStore.fileName)
        let key = identity(Self.model("link-after-read"))
        PrefillReferenceStore(url: url).remember(Self.accepted, for: key)
        #expect(PrefillReferenceStore(url: url).reference(for: key) == Self.accepted, "a good first read")
        // The same URL value now names a link to a valid reference file.
        let target = directory.appendingPathComponent("elsewhere.json")
        try fm.moveItem(at: url, to: target)
        try fm.createSymbolicLink(at: url, withDestinationURL: target)
        #expect(PrefillReferenceStore(url: url).reference(for: key) == nil, "never read through a link")
        #expect(try fm.destinationOfSymbolicLink(atPath: url.path) == target.path)
    }

    @Test("(13) the decision names each lift, byte-equal to the coordinator's strings")
    func theSourcesAreNamed() throws {
        let expected: [(DeadlinePrefillRateSource, String)] = [
            (.floor, "floor"), (.contendedSize, "contended_size"), (.fleetFloor, "fleet_floor"),
        ]
        for (source, raw) in expected {
            #expect(source.rawValue == raw)
            var profile = DeadlineDecisionProfile()
            profile.prefillRateSource = source
            let json = try #require(String(data: JSONEncoder().encode(profile), encoding: .utf8))
            #expect(json.contains("\"prefill_rate_source\":\"\(raw)\""))
        }
    }

    // MARK: contended_size

    @Test("(size-a) a healthy same-size contended cell lifts the all-sizes rate")
    func sameSizeLifts() async {
        let bridge = await reloadedBusySlot(model: Self.model("e1a"), floor: true, context: context(),
            contended: Self.collapsed, sameBand: 800)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == 800 && result.source == .contendedSize)
        await bridge.shutdown()
    }

    @Test("(size-b) a same-size rate as slow as ≈52 changes nothing")
    func slowSameSizeChangesNothing() async {
        let on = await reloadedBusySlot(model: Self.model("e1b"), floor: true, context: context(),
            contended: Self.collapsed, sameBand: Self.collapsed)
        let off = await reloadedBusySlot(model: Self.model("e1b-off"), floor: false, context: context(),
            contended: Self.collapsed, sameBand: Self.collapsed)
        let lifted = await on.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        let today = await off.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(lifted.rate == today.rate && lifted.source == .contended && today.source == .contended)
        await on.shutdown()
        await off.shutdown()
    }

    @Test("(size-c) not used: one sample since restart, stale, another band, or reused")
    func sameSizeRules() {
        var measurements = EnginePerformanceMeasurements()
        let contended = EngineMeasurementActivity.Overlap(contended: true, peakRequests: 4)
        let now = ContinuousClock.now
        measurements.observe("contended_prefill", tps: 800, prompt: 2_000, context: 2_000, cache: "cold",
            overlap: contended, at: now)
        #expect(measurements.freshContendedPrefillRate(promptTokens: 2_178, minimumRun: 2, now: now) == nil,
            "one sample")
        measurements.observe("contended_prefill", tps: 800, prompt: 2_000, context: 2_000, cache: "cold",
            overlap: contended, at: now)
        #expect(measurements.freshContendedPrefillRate(promptTokens: 2_178, minimumRun: 2, now: now) == 800)
        #expect(measurements.freshContendedPrefillRate(promptTokens: 300, minimumRun: 2, now: now) == nil,
            "another band")
        #expect(measurements.freshContendedPrefillRate(promptTokens: 2_178, minimumRun: 2,
            now: now + EnginePerformanceMeasurements.freshness + .seconds(1)) == nil, "stale")

        // A gap restarts the value AND its run: one sample again.
        let later = now + EnginePerformanceMeasurements.freshness + .seconds(5)
        measurements.observe("contended_prefill", tps: 900, prompt: 2_000, context: 2_000, cache: "cold",
            overlap: contended, at: later)
        #expect(measurements.freshContendedPrefillRate(promptTokens: 2_178, minimumRun: 2, now: later) == nil)

        var reused = EnginePerformanceMeasurements()
        for _ in 0..<2 {
            reused.observe("reuse_prefill", tps: 800, prompt: 2_000, context: 4_000, cache: "reused",
                overlap: contended, at: now)
        }
        #expect(reused.freshContendedPrefillRate(promptTokens: 2_178, minimumRun: 2, now: now) == nil, "reused")

        // Several same-band cells: the slowest decides.
        var cells = EnginePerformanceMeasurements()
        for peak in [2, 8] {
            for _ in 0..<2 {
                cells.observe("contended_prefill", tps: peak == 2 ? 900 : 700, prompt: 2_000, context: 2_000,
                    cache: "cold", overlap: .init(contended: true, peakRequests: peak), at: now)
            }
        }
        #expect(cells.freshContendedPrefillRate(promptTokens: 2_178, minimumRun: 2, now: now) == 700)
    }

    @Test("(size-d) a first-ever load: unprojected until a contended rate exists, then the same-size lift acts")
    func firstEverLoad() async {
        let bridge = await makeBridge(model: Self.model("e1d"), floor: true, context: context())
        await bridge.markBusyForRateFloorTest()
        let before = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(before.rate == nil && before.source == .unavailable, "as today")
        for id in ["band-1", "band-2"] {
            await bridge.applyRateObservation(observation("contended_prefill", tps: 800, prompt: 2_000,
                contended: true), requestID: id, calibration: false)
        }
        await bridge.applyRateObservation(observation("contended_prefill", tps: Self.collapsed, prompt: Self.smallerBandPrompt,
            contended: true), requestID: "short", calibration: false)
        let after = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(after.rate == 800 && after.source == .contendedSize)
        await bridge.shutdown()
    }

    // MARK: fleet_floor

    @Test("(S-a) a shipped entry floors a slot with no own reference")
    func fleetEntryFloors() async {
        let model = Self.model("s-a")
        let bridge = await reloadedBusySlot(model: model, floor: true,
            context: context(fleet: [fleetEntry(model, p10: 3_000)]), contended: Self.collapsed)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == 3_000 * DeadlineRateFloor.fraction && result.source == .fleetFloor)
        await bridge.shutdown()
    }

    @Test("(S-b) a chip or build with no entry gets no fleet floor")
    func unknownKeyIsNoFloor() async {
        let model = Self.model("s-b")
        let otherChip = DeadlineRateFloor.FleetEntry(modelID: model, artifactSHA256: Self.artifact,
            chipFamily: "M5", chipTier: "Max", gpuCores: 40, p10IsolatedPrefillTps: 3_000, macCount: 7)
        let otherBuild = DeadlineRateFloor.FleetEntry(modelID: model, artifactSHA256: "another-artifact",
            chipFamily: "M5", chipTier: "Ultra", gpuCores: 80, p10IsolatedPrefillTps: 3_000, macCount: 7)
        let bridge = await reloadedBusySlot(model: model, floor: true,
            context: context(fleet: [otherChip, otherBuild]), contended: Self.collapsed)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == Self.collapsed && result.source == .contended)
        await bridge.shutdown()
    }

    @Test("(S-c) this Mac's own reference wins; the shipped one is not read beside it")
    func ownReferenceWins() async {
        let model = Self.model("s-c")
        let ctx = context(fleet: [fleetEntry(model, p10: 6_000)])
        ctx.store?.remember(Self.accepted, for: identity(model))
        let bridge = await reloadedBusySlot(model: model, floor: true, context: ctx, contended: Self.collapsed)
        let result = await bridge.rateFloorTestAdmission(prompt: Self.medianRefusalPrompt)
        #expect(result.rate == Self.accepted * DeadlineRateFloor.fraction && result.source == .floor)
        await bridge.shutdown()
    }

    @Test("(S-d) the shipped table is EMPTY in this commit, and every shipped row is valid")
    func theShippedTable() {
        #expect(DeadlineRateFloorFleetData.entries.isEmpty, "rows arrive only by a reviewed diff")
        for entry in DeadlineRateFloorFleetData.entries {
            #expect(DeadlineRateFloor.isValidFleetEntry(entry), "\(entry.modelID) \(entry.chipFamily) \(entry.chipTier)")
        }
        var keys = Set<String>()
        for entry in DeadlineRateFloorFleetData.entries {
            let key = [entry.modelID, entry.artifactSHA256, entry.chipFamily, entry.chipTier, "\(entry.gpuCores)"]
                .joined(separator: "|")
            #expect(keys.insert(key).inserted, "duplicate row \(key)")
        }
        #expect(DeadlineRateFloor.shippedFleet.count == DeadlineRateFloorFleetData.entries.count)
    }

    @Test("(S-e) first use skips each bad row")
    func badRowsAreSkipped() {
        let good = fleetEntry("m", p10: 3_000)
        let bad: [DeadlineRateFloor.FleetEntry] = [
            .init(modelID: "", artifactSHA256: "h", chipFamily: "M5", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: 3_000, macCount: 7),
            .init(modelID: "m", artifactSHA256: "", chipFamily: "M5", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: 3_000, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M9", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: 3_000, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "Unknown", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: 3_000, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M5", chipTier: "Giant", gpuCores: 80,
                p10IsolatedPrefillTps: 3_000, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M5", chipTier: "Ultra", gpuCores: 0,
                p10IsolatedPrefillTps: 3_000, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M5", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: .nan, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M5", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: 0, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M5", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: DeadlineRateFloor.fleetRateSanityCap, macCount: 7),
            .init(modelID: "m", artifactSHA256: "h", chipFamily: "M5", chipTier: "Ultra", gpuCores: 80,
                p10IsolatedPrefillTps: 3_000, macCount: DeadlineRateFloor.minimumFleetMacs - 1),
        ]
        #expect(DeadlineRateFloor.isValidFleetEntry(good))
        for entry in bad { #expect(!DeadlineRateFloor.isValidFleetEntry(entry)) }
        let kept = DeadlineRateFloor.validatedFleet(bad + [good])
        #expect(kept.count == 1 && kept.first?.modelID == "m" && kept.first?.artifactSHA256 == Self.artifact)
    }
}

/// A store whose clock the test moves. The store holds the clock itself, so it
/// stays valid after the fixture is released (a test may keep only the store).
private final class BoundedClockStore: @unchecked Sendable {
    private final class Clock: @unchecked Sendable {
        let lock = NSLock()
        var now: Date
        init(_ start: Date) { now = start }
    }
    private let clock: Clock
    let store: PrefillReferenceStore

    init(start: Date, url: URL? = nil) {
        let clock = Clock(start)
        self.clock = clock
        store = PrefillReferenceStore(url: url, now: { clock.lock.withLock { clock.now } })
    }

    func advance(_ seconds: TimeInterval) { clock.lock.withLock { clock.now = clock.now.addingTimeInterval(seconds) } }
}

private extension EngineV2Bridge {
    /// Another model's request is about to submit: the Mac is not idle.
    func markBusyForRateFloorTest() { pendingSubmissionIDs.insert("co-host") }

    func useRateFloorContextForTest(_ context: DeadlineRateFloor.Context) {
        deadlineRateFloorContextOverride = context
    }

    /// What 0.10.24 prices a busy, unmeasured slot at.
    func rateFloorTestContendedAggregate() -> Double? {
        performanceMeasurements.freshRate("contended_prefill")
    }

    func rateFloorTestAdmission(prompt: Int, remainingMs: Int = 10_100)
        -> (rate: Double?, source: DeadlinePrefillRateSource?) {
        var source: DeadlinePrefillRateSource?
        let admission = try? firstTokenDeadlineAdmission(
            deadline: .init(relativeBudgetMilliseconds: Int64(remainingMs)), multimodal: nil,
            requestID: "incoming", promptTokens: prompt, prefillRateSource: &source)
        return (admission?.conservativePrefillTokensPerSecond, source)
    }
}
