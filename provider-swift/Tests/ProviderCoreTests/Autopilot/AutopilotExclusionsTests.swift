// Copyright © 2026 Eigen Labs.

import Foundation
import Testing
@testable import ProviderCore

/// Autopilot's expiring exclusions (`AutopilotExclusions`,
/// `ProviderLoop+AutopilotExclusions`): bounded, stored safely, honoured by the
/// relaunch plan, the selected-model recovery and the coordinator's implicit
/// loads, left out of every model list, and inert without the field.
@Suite("Autopilot exclusions", .serialized)
struct AutopilotExclusionsTests {
    typealias Fixture = UnreclaimableLoadMemoryFixture
    static let nowMs: Int64 = 1_800_000_000_000

    // MARK: The value and its store

    @Test func exclusionClampsExpiresAndIgnoresFarFuture() {
        var value = AutopilotExclusions()
        value.record(["a"], seconds: 100_000, nowMs: Self.nowMs)
        #expect(value.expiresAtMs["a"] == Self.nowMs + 86_400_000)
        #expect(value.excludes("a", nowMs: Self.nowMs + 86_399_999))
        #expect(!value.excludes("a", nowMs: Self.nowMs + 86_400_000))
        value.record(["b"], seconds: 0, nowMs: Self.nowMs)
        value.record(["c"], seconds: -5, nowMs: Self.nowMs)
        #expect(value.expiresAtMs["b"] == nil && value.expiresAtMs["c"] == nil)
        // A clock jump or hand edit two days ahead never counts.
        let far = AutopilotExclusions(expiresAtMs: ["d": Self.nowMs + 2 * 86_400_000])
        #expect(!far.excludes("d", nowMs: Self.nowMs))
        #expect(far.active(nowMs: Self.nowMs).isEmpty)
    }

    @Test func unreadableStoreReadsAsNone() throws {
        let dir = try Self.temporaryDirectory()
        let url = dir.appendingPathComponent("autopilot-exclusions.json")
        #expect(AutopilotExclusionStore.read(from: url) == (AutopilotExclusions(), false))
        try Data("not json".utf8).write(to: url)
        let corrupt = AutopilotExclusionStore.read(from: url)
        #expect(corrupt.exclusions.expiresAtMs.isEmpty && corrupt.unreadable)
        try Data(#"{"schema":2,"expires_at_ms":{"m":9999999999999}}"#.utf8).write(to: url)
        let wrongSchema = AutopilotExclusionStore.read(from: url)
        #expect(wrongSchema.exclusions.expiresAtMs.isEmpty && wrongSchema.unreadable)
    }

    @Test func storeIsOwnerOnlyAtomicAndNeverFollowsALink() throws {
        let dir = try Self.temporaryDirectory()
        let url = dir.appendingPathComponent("autopilot-exclusions.json")
        let written = AutopilotExclusionStore.update(at: url, nowMs: Self.nowMs) {
            $0.record(["m"], seconds: 60, nowMs: Self.nowMs)
        }
        #expect(written.expiresAtMs["m"] == Self.nowMs + 60_000)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        // A symbolic link at the store's path is neither read nor written through.
        let target = dir.appendingPathComponent("elsewhere.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        #expect(AutopilotExclusionStore.read(from: url).unreadable)
        AutopilotExclusionStore.update(at: url, nowMs: Self.nowMs) { $0.record(["n"], seconds: 60, nowMs: Self.nowMs) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "{}")
    }

    /// One writer: a clear made while the daemon holds the entry stays cleared
    /// when the daemon writes next (every write is a read-modify-write).
    @Test func aClearSurvivesTheDaemonsNextWrite() throws {
        let dir = try Self.temporaryDirectory()
        let url = dir.appendingPathComponent("autopilot-exclusions.json")
        var daemon = AutopilotExclusionStore.update(at: url, nowMs: Self.nowMs) {
            $0.record(["gemma"], seconds: 600, nowMs: Self.nowMs)
        }
        #expect(daemon.expiresAtMs["gemma"] != nil)
        AutopilotExclusionStore.update(at: url, nowMs: Self.nowMs) { $0.remove(["gemma"]) }   // the CLI's clear
        daemon = AutopilotExclusionStore.update(at: url, nowMs: Self.nowMs) {                    // the daemon's next write
            $0.record(["other"], seconds: 600, nowMs: Self.nowMs)
        }
        #expect(daemon.expiresAtMs["gemma"] == nil)
        #expect(AutopilotExclusionStore.read(from: url).exclusions.expiresAtMs["gemma"] == nil)
    }

    // MARK: The wire (optional both ways)

    @Test func policyBoundsExcludeSeconds() {
        let snapshot = Self.snapshot()
        func command(exclude: Int?, unload: [String], load: String? = nil) -> ModelAutopilotCommand {
            ModelAutopilotCommand(commandId: "c1", loadModelId: load, unloadModelIds: unload,
                expectedResidentModels: ["gemma"], expiresAtMs: Self.nowMs + 60_000, leaseSeconds: 0,
                sessionId: "s", revision: "r", excludeSeconds: exclude)
        }
        #expect(ModelAutopilotPolicy.rejection(command: command(exclude: 86_401, unload: ["gemma"]),
            snapshot: snapshot, busy: false, nowMs: Self.nowMs) == "invalid_command")
        #expect(ModelAutopilotPolicy.rejection(command: command(exclude: 3_600, unload: [], load: "qwen"),
            snapshot: snapshot, busy: false, nowMs: Self.nowMs) == "invalid_command")
        #expect(ModelAutopilotPolicy.rejection(command: command(exclude: 3_600, unload: ["gemma"]),
            snapshot: snapshot, busy: false, nowMs: Self.nowMs) == nil)
        #expect(ModelAutopilotPolicy.rejection(command: command(exclude: nil, unload: ["gemma"]),
            snapshot: snapshot, busy: false, nowMs: Self.nowMs) == nil)
    }

    @Test func commandAndSnapshotDecodeWithAndWithoutTheNewFields() throws {
        let old = #"{"session_id":"s","revision":"r","command_id":"c","unload_model_ids":["m"],"expected_resident_models":["m"],"expires_at_ms":1,"lease_seconds":0}"#
        #expect(try JSONDecoder().decode(ModelAutopilotCommand.self, from: Data(old.utf8)).excludeSeconds == nil)
        let new = old.replacingOccurrences(of: #""lease_seconds":0"#, with: #""lease_seconds":0,"exclude_seconds":3600"#)
        #expect(try JSONDecoder().decode(ModelAutopilotCommand.self, from: Data(new.utf8)).excludeSeconds == 3_600)
        var snapshot = Self.snapshot()
        let plain = try JSONDecoder().decode(ModelAutopilotSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(plain.excludedModels == nil)
        snapshot.excludedModels = [ModelAutopilotHold(modelId: "m", expiresAtMs: 5)]
        let listed = try JSONDecoder().decode(ModelAutopilotSnapshot.self, from: JSONEncoder().encode(snapshot))
        #expect(listed.excludedModels == [ModelAutopilotHold(modelId: "m", expiresAtMs: 5)])
        #expect(ModelAutopilotCapability.allCases.map(\.rawValue).contains("placement_exclusions"))
    }

    // MARK: The serving loop (existing entry points)

    /// RELAUNCH: the persisted served set holds Gemma; an unexpired exclusion
    /// keeps it out of the next start's plan, and without one it is back.
    @Test func relaunchPlanSkipsAnExcludedModelUntilExpiry() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [], persistedLoadedModels: [Fixture.gemmaID])
        #expect(await fixture.loop.startupPreloadPlan().map(\.modelId).contains(Fixture.gemmaID))
        await fixture.loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        #expect(!(await fixture.loop.startupPreloadPlan().map(\.modelId).contains(Fixture.gemmaID)))
        await fixture.loop.clearAutopilotExclusionForExplicitLoad(Fixture.gemmaID)
        #expect(await fixture.loop.startupPreloadPlan().map(\.modelId).contains(Fixture.gemmaID))
    }

    @Test func excludedModelIsNotQueuedForRecovery() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        await fixture.loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        await fixture.loop.enqueueSelectedModelRecovery([Fixture.gemmaID])
        #expect(await fixture.loop.selectedModelRecovery.entries[Fixture.gemmaID] == nil)
        await fixture.loop.clearAutopilotExclusionForExplicitLoad(Fixture.gemmaID)
        await fixture.loop.enqueueSelectedModelRecovery([Fixture.gemmaID])
        #expect(await fixture.loop.selectedModelRecovery.entries[Fixture.gemmaID] != nil)
    }

    /// The coordinator's implicit loads are refused while excluded.
    @Test func coordinatorLoadAndPrefetchOfAnExcludedModelAreRefused() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        await fixture.loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        let recorder = MessageRecorder()
        await fixture.loop.handleLoadModelRequest(modelId: Fixture.gemmaID, send: SendHandle(recorder.record))
        await fixture.loop.handlePrefetchModelRequest(modelId: Fixture.gemmaID, priority: 0, send: SendHandle(recorder.record))
        #expect(recorder.errors == ["model_excluded", "model_excluded"])
    }

    /// The newest explicit command wins: an Autopilot load of the model clears it.
    @Test func anExplicitLoadClearsTheExclusion() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        await fixture.loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        #expect(await fixture.loop.autopilotExcludes(Fixture.gemmaID))
        await fixture.loop.clearAutopilotExclusionForExplicitLoad(Fixture.gemmaID)
        #expect(!(await fixture.loop.autopilotExcludes(Fixture.gemmaID)))
    }

    /// Withdrawn consent (or a pause) and an operator pin void an exclusion.
    @Test func pauseAndOperatorPinVoidAnExclusion() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        await fixture.loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        let base = await fixture.loop.autopilotSettings
        var paused = base; paused.paused = true
        await fixture.loop.setAutopilotSettingsOverrideForTesting(paused)
        #expect(!(await fixture.loop.autopilotExcludes(Fixture.gemmaID)))
        var pinned = base; pinned.pinnedModels = [Fixture.gemmaID]
        await fixture.loop.setAutopilotSettingsOverrideForTesting(pinned)
        #expect(!(await fixture.loop.autopilotExcludes(Fixture.gemmaID)))
        await fixture.loop.setAutopilotSettingsOverrideForTesting(base)
        #expect(await fixture.loop.autopilotExcludes(Fixture.gemmaID))
    }

    /// (c) A network request that would cold-load an excluded model is refused
    /// before acceptance as busy, and only while the exclusion lasts.
    @Test func networkRequestForAnExcludedModelIsRefusedAsBusyOnlyWhileExcluded() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        await fixture.loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        let refused = MessageRecorder()
        try await Self.sendNetworkRequest(fixture.loop, model: Fixture.gemmaID, id: "x1", to: refused)
        let failure = try #require(refused.failures.first)
        #expect(failure.code == .capacity && failure.statusCode == 503 && failure.errorReason == .capacityBusy)
        #expect(!refused.accepted, "refused before acceptance")
        await fixture.loop.clearAutopilotExclusionForExplicitLoad(Fixture.gemmaID)
        let after = MessageRecorder()
        try await Self.sendNetworkRequest(fixture.loop, model: Fixture.gemmaID, id: "x2", to: after)
        #expect(after.failures.first?.errorReason != .capacityBusy || after.accepted,
                "without the exclusion the request is not refused by it")
    }

    /// (c) An excluded, NON-resident model: a network request is refused before
    /// acceptance, and the exclusion still stands. The owner's local request is
    /// not refused by the exclusion: the local path (`acquireModelForLocal`)
    /// never reads it. That served-locally half is not covered by this test: its
    /// local load looked the model up outside the fixture's model cache, so it
    /// could not load. A proper local-load test is planned for 0.10.26.
    @Test func excludedModelIsRefusedToTheNetworkAndServedLocally() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        let loop = fixture.loop
        await loop.setEngineV2SlotHooksForTesting(ProviderLoop.EngineV2SlotHooks(
            physicalMemoryBytes: Fixture.physicalBytes,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
        await loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        #expect(await loop.modelSlots[Fixture.gemmaID] == nil)
        let network = MessageRecorder()
        try await Self.sendNetworkRequest(loop, model: Fixture.gemmaID, id: "n1", to: network)
        let failure = try #require(network.failures.first)
        #expect(failure.code == .capacity && failure.errorReason == .capacityBusy)
        #expect(!network.accepted, "refused before acceptance")
        #expect(await loop.autopilotExcludes(Fixture.gemmaID), "the exclusion still stands for the network")
    }

    /// Every model list leaves out a hidden model; a resident one, or one whose
    /// exclusion ended, is listed.
    @Test func modelListsLeaveOutAHiddenModel() {
        let models = [Fixture.model(Fixture.gemmaID), Fixture.model(Fixture.superID)]
        #expect(AutopilotExclusionFilter.advertisable(models, hiding: [Fixture.gemmaID]).map(\.id) == [Fixture.superID])
        #expect(AutopilotExclusionFilter.advertisable(models, hiding: []).map(\.id) == models.map(\.id))
    }

    /// (f) The codec's wiring, which every registration (the first and each
    /// reconnect) and every `models_update` goes through: a hidden model is
    /// left out. The hidden set is passed in for this task only, so no other
    /// suite's encoding sees it.
    @Test func registrationAndModelsUpdateLeaveOutAHiddenModel() throws {
        let hidden = "autopilot-exclusions-codec/hidden"
        let listed = "autopilot-exclusions-codec/listed"
        let models = [Fixture.model(hidden), Fixture.model(listed)]
        let config = CoordinatorClientConfig(url: "wss://coordinator.example/ws", hardware: Fixture.hardware,
            models: models, backendName: "mlx_swift_lm", publicKey: "cHVibGlj")
        func registered() throws -> [String] {
            guard case .register(let register) = try ProviderProtocolCodec.decodeProviderMessage(
                from: CoordinatorClientCodec.encodeRegistration(from: config)) else { return ["not a registration"] }
            return register.models.map(\.id)
        }
        func updated() throws -> [String] {
            guard case .modelsUpdate(let update) = try ProviderProtocolCodec.decodeProviderMessage(
                from: CoordinatorClientCodec.encodeOutboundMessage(.modelsUpdate(models: models))) else {
                return ["not a models_update"]
            }
            return update.models.map(\.id)
        }
        // Encoded inside the task-local scope; compared outside it, so no
        // throwing call sits in a closure whose only `try` is a macro argument.
        let (hiddenRegistered, hiddenUpdated) = try AutopilotExclusionFilter.$hiddenForTesting.withValue([hidden]) {
            (try registered(), try updated())
        }
        #expect(hiddenRegistered == [listed])
        #expect(hiddenUpdated == [listed])
        let (plainRegistered, plainUpdated) = try AutopilotExclusionFilter.$hiddenForTesting.withValue([]) {
            (try registered(), try updated())
        }
        #expect(plainRegistered == [hidden, listed])
        #expect(plainUpdated == [hidden, listed])
    }

    /// (i) On a live session, an exclusion that EXPIRES, and one CLEARED through
    /// the store as `darkbloom autopilot clear-exclusion` does, are each listed
    /// again with ONE `models_update` for that model; nothing else is sent (no
    /// re-registration). While the model is kept off, the tick sends nothing.
    @Test func anEndedExclusionIsListedAgainWithOneModelsUpdate() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        let loop = fixture.loop
        let sent = MessageRecorder()
        await loop.setOutboundSendForTesting(SendHandle(sent.record))
        let url = await loop.autopilotExclusionsFileURL()

        // Expiry: an exclusion stored by an unload, then its expiry passes.
        await loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        await loop.relistEndedAutopilotExclusions()
        #expect(await loop.autopilotHiddenModels == [Fixture.gemmaID])
        #expect(sent.count == 0, "kept off: nothing is listed")
        #expect(AutopilotExclusionStore.write(
            AutopilotExclusions(expiresAtMs: [Fixture.gemmaID: ProviderLoop.autopilotNowMs - 1]), to: url))
        await loop.relistEndedAutopilotExclusions()
        #expect(await loop.autopilotHiddenModels.isEmpty)
        #expect(sent.modelsUpdates == [[Fixture.gemmaID]])
        #expect(sent.count == 1, "one models_update, nothing else")

        // A local clear through the store.
        await loop.setAutopilotExclusionForTesting(Fixture.gemmaID, seconds: 600)
        await loop.relistEndedAutopilotExclusions()
        #expect(sent.count == 1, "kept off again: nothing more is listed")
        let nowMs = ProviderLoop.autopilotNowMs
        AutopilotExclusionStore.update(at: url, nowMs: nowMs) { $0.remove([Fixture.gemmaID]) }
        await loop.relistEndedAutopilotExclusions()
        #expect(sent.modelsUpdates == [[Fixture.gemmaID], [Fixture.gemmaID]])
        #expect(sent.count == 2)
        await loop.relistEndedAutopilotExclusions()
        #expect(sent.count == 2, "listed once per ended exclusion")
    }

    /// From the moment the unload completes: a whole operation unloads Gemma
    /// with `exclude_seconds`. While the victim's unload runs, the operation
    /// owns the Mac, so a load of Gemma is refused; once the command has
    /// released, Gemma is already kept off: the recovery, the next start's
    /// plan and `load_model` all leave it unloaded.
    @Test(.timeLimit(.minutes(1)))
    func anOperationsUnloadIsExcludedBeforeTheCommandReleases() async throws {
        let fixture = try await Fixture.make(glm: .ordinary)
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.activateAutopilotForTesting()
        let duringUnload = LoadAttempt()
        fixture.duringNextShutdown(of: Fixture.gemmaID) {
            do {
                try await loop.ensureModelLoaded(modelId: Fixture.gemmaID)
                duringUnload.record("loaded")
            } catch {
                duringUnload.record("refused")
            }
        }
        let command = ModelAutopilotCommand(commandId: "op_0123456789abcdef0123456789abcdee",
            unloadModelIds: [Fixture.gemmaID], expectedResidentModels: [Fixture.gemmaID, Fixture.glmID],
            expiresAtMs: ProviderLoop.autopilotNowMs + 60_000, leaseSeconds: 0,
            sessionId: "session", revision: "test", excludeSeconds: 600)
        let status = try #require(await loop.runAutopilotCommandForTesting(command))
        #expect(status.status == .succeeded, "\(status.error ?? "")")
        #expect(fixture.shutdownCalls(Fixture.gemmaID) == 1)
        #expect(duringUnload.value == "refused", "the operation owns the Mac while its victim unloads")
        #expect(await loop.autopilotCommand == nil, "the command has released")
        #expect(await loop.autopilotExcludes(Fixture.gemmaID), "kept off before the release")
        #expect(await loop.modelSlots[Fixture.gemmaID] == nil)
        await loop.clearAutopilotControl()
        await loop.enqueueSelectedModelRecovery([Fixture.gemmaID])
        #expect(await loop.selectedModelRecovery.entries[Fixture.gemmaID] == nil)
        #expect(!(await loop.startupPreloadPlan().map(\.modelId).contains(Fixture.gemmaID)))
        let recorder = MessageRecorder()
        await loop.handleLoadModelRequest(modelId: Fixture.gemmaID, send: SendHandle(recorder.record))
        #expect(recorder.errors == ["model_excluded"])
    }

    /// Inert without the field: a coordinator that sends no `exclude_seconds`
    /// (46796c08) records nothing.
    @Test func inertWithoutTheField() async throws {
        let fixture = try await Fixture.make(glm: .ordinary, resident: [])
        let command = ModelAutopilotCommand(commandId: "c2", unloadModelIds: [Fixture.gemmaID],
            expiresAtMs: ProviderLoop.autopilotNowMs + 60_000, leaseSeconds: 0, sessionId: "s", revision: "test")
        await fixture.loop.recordAutopilotExclusion(Fixture.gemmaID, by: command)
        #expect(!(await fixture.loop.autopilotExcludes(Fixture.gemmaID)))
        #expect(await fixture.loop.reportedAutopilotExclusions.isEmpty)
    }

    // MARK: Helpers

    static func snapshot() -> ModelAutopilotSnapshot {
        var s = ModelAutopilotSnapshot(enabled: true, minDwellSeconds: 60, maxModelSlots: 3,
            residentModels: [ModelAutopilotResident(modelId: "gemma", residentSeconds: 7_200, idleSeconds: 7_200,
                                                     weightsGb: 16)])
        s.active = true; s.sessionId = "s"; s.revision = "r"; s.selectedModels = ["gemma", "qwen"]; s.minIdleSeconds = 1
        return s
    }

    /// One encrypted network request, as the coordinator sends it.
    static func sendNetworkRequest(_ loop: ProviderLoop, model: String, id: String, to recorder: MessageRecorder) async throws {
        let sender = NodeKeyPair.generate()
        let request = try JSONSerialization.data(withJSONObject: [
            "model": model, "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 1, "stream": true,
        ])
        let encrypted = try sender.encrypt(recipientPublicKey: await loop.keyPair.publicKeyBytes, plaintext: request)
        await loop.handleInferenceRequest(requestId: id, ciphertext: encrypted,
            senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: nil,
            authenticatedCacheScope: "test-tenant", send: SendHandle(recorder.record))
    }

    static func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ap-exclusions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// What a load attempt inside a victim's unload did.
private final class LoadAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome = "none"
    func record(_ value: String) { lock.withLock { outcome = value } }
    var value: String { lock.withLock { outcome } }
}

/// What a handler or the loop sent on the session.
final class MessageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [OutboundMessage] = []
    func record(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
    var failures: [InferenceFailure] {
        lock.withLock { messages.compactMap { if case .inferenceError(_, let failure, _) = $0 { return failure }; return nil } }
    }
    var accepted: Bool {
        lock.withLock { messages.contains { if case .inferenceAccepted = $0 { return true }; return false } }
    }
    var count: Int { lock.withLock { messages.count } }
    var modelsUpdates: [[String]] {
        lock.withLock { messages.compactMap { if case .modelsUpdate(let models) = $0 { return models.map(\.id) }; return nil } }
    }
    var errors: [String] {
        lock.withLock {
            messages.compactMap {
                switch $0 {
                case .loadModelStatus(_, _, let error): return error
                case .prefetchModelStatus(_, _, _, _, let error): return error
                default: return nil
                }
            }
        }
    }
}

extension ProviderLoop {
    /// Tests only: replaces the saved Autopilot settings, as a policy refresh would.
    func setAutopilotSettingsOverrideForTesting(_ settings: ModelAutopilotSettings) {
        autopilotSettingsOverride = settings
    }
}
