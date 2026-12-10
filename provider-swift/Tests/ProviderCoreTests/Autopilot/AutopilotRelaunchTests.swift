// Copyright © 2026 Eigen Labs.

import Foundation
import Testing
@testable import ProviderCore

/// Autopilot's placements survive a relaunch (`ProviderLoop+AutopilotRelaunch`,
/// `AutopilotPlacementRecord`): kept only when consent, the set, the record
/// and a fresh build allow it, loaded last, listed only as inventory and
/// adopted once verified; the one-time bridge ends after 24 h unless confirmed.
@Suite("Autopilot relaunch placements", .serialized)
struct AutopilotRelaunchTests {
    typealias F = AutopilotPlacementFixture

    /// A consented fixture loop whose loaded-models file lists `persisted`,
    /// with the placement record `record` (none: no file) beside it, and
    /// unchanged files for every build.
    struct Relaunch {
        let fixture: F
        let directory: URL
        var loop: ProviderLoop { fixture.loop }
        var recordURL: URL { directory.appendingPathComponent("autopilot-placements.json") }
        var onDisk: [String: AutopilotPlacementRecord.Entry] { AutopilotPlacementStore.read(from: recordURL).record.placements }

        /// The previous run's daemon-state file, as 0.10.24 wrote it, holds
        /// `priorState`; by default it lists every fixture build as adopted, so
        /// the bridge keeps what the rule allows. Nil writes no file.
        static func make(persisted: [String], resident: [String] = [], consent: Bool = true,
                         record: AutopilotPlacementRecord? = nil, loadedModelsBytes: Data? = nil,
                         priorState: Data? = Relaunch.priorState(adopted: F.all),
                         configure: (inout BackendSettings) -> Void = { _ in }) async throws -> Relaunch {
            let fixture = try await F.make(consent: consent, resident: resident, configure: configure)
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("autopilot-relaunch-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let loaded = directory.appendingPathComponent("loaded-models.json")
            if let loadedModelsBytes {
                try loadedModelsBytes.write(to: loaded)
            } else {
                LoadedModelsStore.write(persisted, to: loaded)
            }
            if let record {
                AutopilotPlacementStore.update(at: directory.appendingPathComponent("autopilot-placements.json")) {
                    $0 = record
                }
            }
            await fixture.loop.setLoadedModelsFileForTesting(loaded)
            let state = directory.appendingPathComponent("daemon-state.json")
            if let priorState { try priorState.write(to: state) }
            await fixture.loop.setDaemonStateFileForTesting(state)
            await fixture.loop.captureAutopilotPriorOwned()
            await fixture.loop.setAutopilotRelaunchFingerprintsForTesting(
                start: Dictionary(uniqueKeysWithValues: F.all.map { ($0, "unchanged") }), current: { _ in "unchanged" })
            return Relaunch(fixture: fixture, directory: directory)
        }

        /// A daemon-state file in 0.10.24's on-disk form: snake-case keys, the
        /// snapshot under `autopilot_state` (`key` names an older writer's key),
        /// written as literal bytes, never by this build's encoder.
        static func priorState(adopted: [String], held: [String] = [], key: String = "autopilot_state") -> Data {
            func list(_ ids: [String]) -> String { ids.map { "\"\($0)\"" }.joined(separator: ",") }
            let holds = held.map { #"{"model_id":"\#($0)","expires_at_ms":1765000000000}"# }.joined(separator: ",")
            let autopilot = #"{"protocol":3,"enabled":true,"consent_enabled":true,"active":true,"selected_models":[],"#
                + #""adopted_models":[\#(list(adopted))],"held_models":[\#(holds)]}"#
            return Data((#"{"schema":1,"pid":4242,"version":"0.10.24","written_at":1765000000.5,"#
                + #""started_at":1764990000.25,""# + key + #"":\#(autopilot)}"#).utf8)
        }
    }

    static func entry(_ origin: AutopilotPlacementRecord.Origin, agoMs: Int64 = 1_000) -> AutopilotPlacementRecord.Entry {
        AutopilotPlacementRecord.Entry(origin: origin, atMs: ProviderLoop.autopilotNowMs - agoMs)
    }

    // MARK: The bridge and the strict rule

    /// The first start without a record keeps an approved, verified placement:
    /// loaded after the operator's model, recorded `bridge`, then adopted and
    /// listed only in the Autopilot inventory, never as ordinary.
    @Test func bridgeKeepsAnApprovedVerifiedPlacementOnTheFirstRestart() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory, F.ordinary], resident: [F.ordinary, F.inventory])
        #expect(AutopilotPlacementStore.read(from: r.recordURL).absent)
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        #expect(await r.loop.startupPreloadPlan().map(\.modelId) == [F.ordinary, F.inventory])
        #expect(r.onDisk[F.inventory]?.origin == .bridge)

        await r.loop.settleAutopilotRelaunch()
        #expect(await r.loop.autopilotPlacementsForTesting.adopted == [F.inventory])
        #expect(await r.loop.autopilotPlacementReport(now: .now).adopted == [F.inventory])
        let ordinary = await r.loop.ordinaryServingModelIDs
        #expect(!ordinary.contains(F.inventory))

        // The registration built from this state lists it as inventory only.
        let config = CoordinatorClientConfig(url: "wss://coordinator.example/ws",
            hardware: ModelLoadingFixtures.defaultHardware, models: [F.model(F.ordinary)],
            backendName: "mlx_swift_lm", publicKey: "cHVibGlj",
            autopilotInventory: [F.model(F.inventory), F.model(F.spare)])
        var snapshot = ModelAutopilotSnapshot(enabled: true, maxModelSlots: 4)
        snapshot.selectedModels = F.all
        let advertised = await r.loop.advertisedIDsForTesting()
        #expect(advertised.contains(F.inventory))
        let data = try CoordinatorClientCodec.encodeRegistration(from: config, models: advertised.map(F.model),
            modelAutopilot: snapshot, ordinaryServingModelIDs: ordinary)
        guard case .register(let register) = try ProviderProtocolCodec.decodeProviderMessage(from: data) else {
            Issue.record("not a registration")
            return
        }
        #expect(!register.models.map(\.id).contains(F.inventory), "never in the ordinary list")
        #expect(register.autopilotInventory?.map(\.id).contains(F.inventory) == true)
    }

    /// Once a record exists, only `placed` is kept: a bridge entry that no
    /// operation confirmed is not kept again, and is dropped.
    @Test func strictOnTheNextRestartKeepsOnlyPlaced() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory, F.spare],
            record: AutopilotPlacementRecord(placements: [F.inventory: Self.entry(.placed), F.spare: Self.entry(.bridge)]))
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        #expect(r.onDisk[F.inventory]?.origin == .placed)
        #expect(r.onDisk[F.spare] == nil)
        #expect(!(await r.loop.advertisedIDsForTesting().contains(F.spare)))
    }

    /// A succeeded operation records `placed`; a model loaded without one is
    /// never `placed`, so after a restart it is not kept or adopted; an
    /// unload drops the entry.
    @Test func aSucceededOperationRecordsPlacedAndAnUnloadDropsIt() async throws {
        let r = try await Relaunch.make(persisted: [], resident: [F.ordinary, F.inventory, F.spare],
                                        record: AutopilotPlacementRecord())
        await r.loop.settleAutopilotOperationForTesting(target: F.inventory)
        #expect(r.onDisk[F.inventory]?.origin == .placed)
        #expect(r.onDisk[F.spare] == nil, "loaded by hand: never placed")

        let next = try await Relaunch.make(persisted: [F.inventory, F.spare], resident: [F.inventory, F.spare],
            record: AutopilotPlacementStore.read(from: r.recordURL).record)
        await next.loop.prepareAutopilotRelaunch()
        #expect(await next.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        await next.loop.settleAutopilotRelaunch()
        #expect(await next.loop.autopilotPlacementsForTesting.adopted == [F.inventory], "the hand-loaded one is not adopted")

        #expect(await r.loop.unloadModel(F.inventory))
        #expect(r.onDisk[F.inventory] == nil)
    }

    /// Nothing is kept without consent, while paused, for an excluded model,
    /// for a model outside the Autopilot set or an ordinary one, or when the
    /// operator lists `preload_models`. The record is written either way.
    @Test func notKeptWhenNotApprovedPausedExcludedConsentOffOrOperatorPreloads() async throws {
        let paused = try await Relaunch.make(persisted: [F.inventory])
        await paused.loop.updateAutopilotSettingsForTesting { $0.paused = true }
        let noConsent = try await Relaunch.make(persisted: [F.inventory], consent: false)
        let excluded = try await Relaunch.make(persisted: [F.inventory])
        await excluded.loop.setAutopilotExclusionForTesting(F.inventory, seconds: 600)
        let unknown = try await Relaunch.make(persisted: ["autopilot-relaunch/not-in-the-set", F.ordinary])
        let preloads = try await Relaunch.make(persisted: [F.inventory]) { $0.preloadModels = [F.ordinary] }
        for r in [paused, noConsent, excluded, unknown, preloads] {
            await r.loop.prepareAutopilotRelaunch()
            #expect(await r.loop.autopilotRelaunchKeptForTesting.isEmpty)
            #expect(!AutopilotPlacementStore.read(from: r.recordURL).absent, "the record now exists")
            #expect(r.onDisk.isEmpty)
        }
        #expect(await preloads.loop.startupPreloadPlan().map(\.modelId) == [F.ordinary])
    }

    /// A shutdown's teardown ends every adoption; the record still holds the
    /// placement for the next start.
    @Test func aShutdownKeepsThePlacementForTheNextStart() async throws {
        let r = try await Relaunch.make(persisted: [], resident: [F.ordinary, F.inventory],
                                        record: AutopilotPlacementRecord())
        await r.loop.settleAutopilotOperationForTesting(target: F.inventory)
        #expect(r.onDisk[F.inventory]?.origin == .placed)
        await r.loop.beginShutdownForTesting()
        await r.loop.reconcileAutopilotPlacements()
        #expect(await r.loop.autopilotPlacementsForTesting.adopted.isEmpty, "the shutdown ended the adoption")
        #expect(r.onDisk[F.inventory]?.origin == .placed, "the record keeps it")
    }

    // MARK: Verified now (the build)

    /// Files changed since this start's hash: not kept. A load whose own hash
    /// differs from the start hash: not adopted, withdrawn and unloaded.
    @Test func aChangedBuildIsNotKept() async throws {
        let changedFiles = try await Relaunch.make(persisted: [F.inventory])
        await changedFiles.loop.setAutopilotRelaunchFingerprintsForTesting(start: [F.inventory: "unchanged"],
                                                                           current: { _ in "changed" })
        await changedFiles.loop.prepareAutopilotRelaunch()
        #expect(await changedFiles.loop.autopilotRelaunchKeptForTesting.isEmpty)

        let changedLoad = try await Relaunch.make(persisted: [F.inventory], resident: [F.inventory])
        await changedLoad.loop.prepareAutopilotRelaunch()
        #expect(await changedLoad.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        await changedLoad.loop.setAutopilotLiveHashForTesting(F.inventory, String(repeating: "b", count: 64))
        await changedLoad.loop.settleAutopilotRelaunch()
        #expect(await changedLoad.loop.autopilotPlacementsForTesting.adopted.isEmpty)
        #expect(!(await changedLoad.loop.advertisedIDsForTesting().contains(F.inventory)))
        #expect(await changedLoad.loop.modelSlots[F.inventory] == nil, "unloaded")
        #expect(changedLoad.onDisk[F.inventory] == nil)
    }

    /// The preload can end after registration: a kept model that does not
    /// settle is not unloaded while an Autopilot operation is loading it.
    @Test func settlingNeverUnloadsTheTargetOfAnOperation() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory], resident: [F.inventory])
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        await r.loop.setAutopilotLiveHashForTesting(F.inventory, String(repeating: "b", count: 64))
        await r.loop.setRelaunchAutopilotCommandForTesting(ModelAutopilotCommand(commandId: "loading",
            loadModelId: F.inventory, expiresAtMs: ProviderLoop.autopilotNowMs + 60_000))
        await r.loop.settleAutopilotRelaunch()
        #expect(await r.loop.autopilotPlacementsForTesting.adopted.isEmpty, "not adopted: the hash differs")
        #expect(await r.loop.modelSlots[F.inventory] != nil, "the operation's target stays loaded")
        await r.loop.setRelaunchAutopilotCommandForTesting(nil)
    }

    /// A build whose managed load verifies every file (a GLM type; its start
    /// hash may be carried from its verified record) is kept like any other
    /// that meets the rule; its relaunch load then verifies every file by hash
    /// (`GLM5NextProviderLoopTests`). A control on today's rule, not a
    /// fail-then-pass: the rule reads no model type.
    @Test func aBuildTheManagedLoadVerifiesIsKeptLikeAnyOther() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory])
        await r.loop.setRelaunchInventoryModelTypeForTesting(F.inventory, "glm5_next")
        #expect(await r.loop.autopilotInventoryModels[F.inventory]?.weightsVerifiedByManagedLoad == true)
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
    }

    // MARK: The bridge keeps only what Autopilot owned before (its owner)

    /// On the first start with a record, the bridge keeps a build only if the
    /// previous run's daemon state lists it as Autopilot's, adopted or held. A
    /// build whose owner is unknown is the operator's and is not kept.
    @Test func theBridgeKeepsOnlyWhatAutopilotOwnedBefore() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory, F.spare],
            priorState: Relaunch.priorState(adopted: [F.inventory]))
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        #expect(r.onDisk[F.inventory]?.origin == .bridge)
        #expect(r.onDisk[F.spare] == nil, "its owner is unknown: the operator's")
    }

    @Test func aHeldBuildIsAutopilotsToo() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory, F.spare],
            priorState: Relaunch.priorState(adopted: [], held: [F.spare]))
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.spare])
    }

    /// No previous file, a garbage one or one without Autopilot's fields: the
    /// owner is unknown, so nothing is kept as Autopilot's.
    @Test func anUnknownOwnerKeepsNothing() async throws {
        for prior in [nil, Data("not json".utf8), Data(#"{"schema":1,"pid":1}"#.utf8),
                      Data(#"{"autopilot":{"adopted_models":"x"}}"#.utf8),
                      Data(#"{"autopilot_state":{"adopted_models":"x"}}"#.utf8)] as [Data?] {
            let r = try await Relaunch.make(persisted: [F.inventory], resident: [F.inventory], priorState: prior)
            await r.loop.prepareAutopilotRelaunch()
            #expect(await r.loop.autopilotRelaunchKeptForTesting.isEmpty)
            #expect(r.onDisk.isEmpty)
        }
    }

    /// A build Autopilot itself loaded before the update is still adopted
    /// after it; an operator's ordinary model still loads and is advertised.
    @Test func autopilotsOwnBuildStaysAdoptedAndTheOperatorsStillServes() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory, F.ordinary], resident: [F.ordinary, F.inventory],
            priorState: Relaunch.priorState(adopted: [F.inventory]))
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.startupPreloadPlan().map(\.modelId) == [F.ordinary, F.inventory])
        await r.loop.settleAutopilotRelaunch()
        #expect(await r.loop.autopilotPlacementsForTesting.adopted == [F.inventory])
        #expect(await r.loop.ordinaryServingModelIDs.contains(F.ordinary))
        #expect(await r.loop.isModelAdvertised(F.ordinary))

        let operatorsOnly = try await Relaunch.make(persisted: [F.ordinary, F.inventory],
            resident: [F.ordinary, F.inventory], priorState: Relaunch.priorState(adopted: []))
        await operatorsOnly.loop.prepareAutopilotRelaunch()
        #expect(await operatorsOnly.loop.startupPreloadPlan().map(\.modelId) == [F.ordinary])
        #expect(await operatorsOnly.loop.isModelAdvertised(F.ordinary))
        await operatorsOnly.loop.settleAutopilotRelaunch()
        #expect(await operatorsOnly.loop.autopilotPlacementsForTesting.adopted.isEmpty)
    }

    /// The placed path ignores the previous daemon state.
    @Test func aRecordedPlacementIgnoresThePreviousState() async throws {
        let record = AutopilotPlacementRecord(placements: [F.inventory: Self.entry(.placed)])
        let r = try await Relaunch.make(persisted: [F.inventory], record: record, priorState: nil)
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
    }

    /// The minimal read finds the models in 0.10.24's literal bytes and in a
    /// file this build's own writer wrote.
    @Test func thePreviousOwnerReadsBothFileForms() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prior-owner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appendingPathComponent("old.json")
        try Relaunch.priorState(adopted: [F.inventory], held: [F.spare]).write(to: old)
        #expect(ProviderLoop.autopilotPriorOwned(at: old) == [F.inventory, F.spare])
        let legacy = dir.appendingPathComponent("legacy.json")
        try Relaunch.priorState(adopted: [F.spare], key: "autopilot").write(to: legacy)
        #expect(ProviderLoop.autopilotPriorOwned(at: legacy) == [F.spare])

        var snapshot = ModelAutopilotSnapshot(enabled: true)
        snapshot.adoptedModels = [F.inventory]
        snapshot.heldModels = [ModelAutopilotHold(modelId: F.spare, expiresAtMs: 1_765_000_000_000)]
        let current = dir.appendingPathComponent("current.json")
        DaemonStateFile.write(DaemonState(pid: 4242, version: "test", writtenAt: 1, startedAt: 1, autopilot: snapshot),
            to: current)
        #expect(ProviderLoop.autopilotPriorOwned(at: current) == [F.inventory, F.spare])
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: current)) as? [String: Any]
        #expect(written?["autopilot_state"] != nil, "the daemon state's own key for the snapshot")
        #expect(ProviderLoop.autopilotPriorOwned(at: dir.appendingPathComponent("absent.json")) == nil)
    }

    /// The update restart: 0.10.24 wrote `loaded-models.json` in these exact
    /// bytes, and no placement record. The bridge applies.
    @Test func rolloutFileFrom0_10_24IsRead() async throws {
        let bytes = Data(#"{"models":["placement-inventory","placement-ordinary"],"schema":1,"updated_at":1765000000.25}"#.utf8)
        let r = try await Relaunch.make(persisted: [], loadedModelsBytes: bytes)
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting == [F.inventory])
        #expect(r.onDisk[F.inventory]?.origin == .bridge)
    }

    /// (g) The operator's models come first; a kept placement only follows.
    @Test func operatorModelsLoadFirst() async throws {
        let r = try await Relaunch.make(persisted: [F.inventory, F.spare, F.ordinary])
        await r.loop.prepareAutopilotRelaunch()
        let plan = await r.loop.startupPreloadPlan().map(\.modelId)
        #expect(plan.first == F.ordinary)
        #expect(Set(plan.dropFirst()) == [F.inventory, F.spare])
    }

    // MARK: The record

    @Test func placementStoreIsOwnerOnlyAtomicAndNeverFollowsALink() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("autopilot-placements-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("autopilot-placements.json")
        #expect(AutopilotPlacementStore.read(from: url).absent)
        AutopilotPlacementStore.update(at: url) { _ in }
        #expect(!AutopilotPlacementStore.read(from: url).absent, "an empty record is still written")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        let target = directory.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let linked = AutopilotPlacementStore.read(from: url)
        #expect(linked.unreadable && !linked.absent)
        AutopilotPlacementStore.update(at: url) { $0.placements["m"] = Self.entry(.placed) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "{}")

        // An unreadable record is strict: nothing is bridged.
        let r = try await Relaunch.make(persisted: [F.inventory])
        try Data("not json".utf8).write(to: r.recordURL)
        await r.loop.prepareAutopilotRelaunch()
        #expect(await r.loop.autopilotRelaunchKeptForTesting.isEmpty)
    }

    // MARK: The 24-hour bound on the bridge

    /// A bridge entry no operation confirmed within 24 h (or one dated in the
    /// future) ends: un-adopted, withdrawn and unloaded. A confirmed one stays.
    @Test func anUnconfirmedBridgeEntryEndsAfter24Hours() async throws {
        for startOffsetMs: Int64 in [-(86_400_000 + 1), 60_000] {
            let r = try await Relaunch.make(persisted: [F.inventory], resident: [F.inventory])
            await r.loop.prepareAutopilotRelaunch()
            await r.loop.settleAutopilotRelaunch()
            #expect(await r.loop.autopilotPlacementsForTesting.adopted == [F.inventory])
            await r.loop.setAutopilotPlacementStartForTesting(F.inventory,
                atMs: ProviderLoop.autopilotNowMs + startOffsetMs)
            await r.loop.expireAutopilotBridgePlacements()
            #expect(await r.loop.autopilotPlacementsForTesting.adopted.isEmpty, "\(startOffsetMs)")
            #expect(await r.loop.modelSlots[F.inventory] == nil, "\(startOffsetMs)")
            #expect(r.onDisk[F.inventory] == nil, "\(startOffsetMs)")
        }

        let confirmed = try await Relaunch.make(persisted: [F.inventory], resident: [F.inventory])
        await confirmed.loop.prepareAutopilotRelaunch()
        await confirmed.loop.settleAutopilotRelaunch()
        await confirmed.loop.settleAutopilotOperationForTesting(target: F.inventory)
        await confirmed.loop.setAutopilotPlacementStartForTesting(F.inventory,
            atMs: ProviderLoop.autopilotNowMs - 86_400_000 - 1)
        await confirmed.loop.expireAutopilotBridgePlacements()
        #expect(await confirmed.loop.autopilotPlacementsForTesting.adopted == [F.inventory])
        #expect(confirmed.onDisk[F.inventory]?.origin == .placed)
    }
}

/// The relaunch tests' own seam: an Autopilot operation in flight.
private extension ProviderLoop {
    func setRelaunchAutopilotCommandForTesting(_ command: ModelAutopilotCommand?) {
        autopilotCommand = command
    }

    func setRelaunchInventoryModelTypeForTesting(_ id: String, _ modelType: String) {
        autopilotInventoryModels[id]?.modelType = modelType
    }
}
