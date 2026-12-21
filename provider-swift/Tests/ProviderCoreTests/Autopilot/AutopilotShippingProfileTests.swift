import Foundation
import Testing
@testable import ProviderCore

extension SDKFeatureDefaults.AppliedShippingProfile {
    /// The M5 Ultra profile as a process that applied it at start for `model` records it (two of its process-wide
    /// keys, never read here by value).
    static func profiled(_ model: String) -> Self {
        .init(name: "Qwen4-35B-A3B, Apple M5 Ultra", model: model,
              settings: ["MLX_ENABLE_TF32": "0", "DARKBLOOM_CBV2_STEP_TOKENS": "6208"])
    }
}

/// A process that applied a shipping profile at start loads no other model. With consent its snapshot says
/// `plannable: false` (`unplannable_reason` `shipping_profile`), and an Autopilot operation whose
/// target the profile refuses is refused with `model_load_refused_profile` before it reserves residency, unloads
/// a victim, publishes its target or reaches the load (which used to unload the victims first and leave the Mac
/// without the model it served). An operation for the profiled model itself runs. The scripted 256 GB machine of
/// `UnreclaimableLoadMemoryFixture` stands in: Super or GLM plays the profiled A3B.
@Suite("Autopilot under a shipping profile", .serialized)
struct AutopilotShippingProfileTests {
    private typealias Fixture = UnreclaimableLoadMemoryFixture
    static let code = "model_load_refused_profile"

    private static func operation(_ id: String, load: String, unload: [String], residents: [String])
        -> ModelAutopilotCommand {
        ModelAutopilotCommand(commandId: id, loadModelId: load, unloadModelIds: unload,
            expectedResidentModels: residents, expiresAtMs: ProviderLoop.autopilotNowMs + 60_000, leaseSeconds: 0,
            sessionId: "session", revision: "test")
    }

    /// Gemma and Super resident, GLM cold in the Autopilot set, under a live lease; Super is the profiled model.
    private static func profiledSuper() async throws -> Fixture {
        let fixture = try await Fixture.make(glm: .autopilotInventory, resident: [Fixture.gemmaID])
        let loop = fixture.loop
        await fixture.install(Fixture.superID, idleFor: .seconds(3_600))
        await loop.ageAutopilotResidentsForTesting()
        await loop.activateAutopilotForTesting()
        await loop.setProductionServesForTesting { nil }
        await loop.setAppliedShippingProfileForTesting(.profiled(Fixture.superID))
        return fixture
    }

    // MARK: - Advertising

    /// The published snapshot's `model_autopilot` object as the wire encodes it (heartbeat, status).
    private static func encodedSnapshot(_ loop: ProviderLoop) async throws -> [String: Any] {
        await loop.publishModelAutopilotSnapshot()
        let snapshot = try #require(await loop.state.modelAutopilot)
        return try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
    }

    /// With consent, a profiled process says `plannable: false` and why, and nothing else changes: `enabled` and
    /// `consent_enabled` stay truthful. Without a profile, or with one whose settings operator values all kept,
    /// neither key is sent (never `plannable: true`).
    @Test func aConsentedProfiledMacIsNotPlannable() async throws {
        let loop = try await autopilotTestLoop(enabled: true)
        #expect(await loop.autopilotPlannable, "no profile applied in the test process")
        let before = try await Self.encodedSnapshot(loop)
        #expect(before["plannable"] == nil && before["unplannable_reason"] == nil)

        await loop.setAppliedShippingProfileForTesting(.profiled("target"))
        #expect(await loop.autopilotPlannable == false)
        let profiled = try await Self.encodedSnapshot(loop)
        #expect(profiled["plannable"] as? Bool == false)
        #expect(profiled["unplannable_reason"] as? String == "shipping_profile")
        for key in ["enabled", "consent_enabled", "active", "paused", "observe_only", "cached_only"] {
            #expect(profiled[key] as? Bool == before[key] as? Bool, "\(key)")
        }
        #expect(profiled["enabled"] as? Bool == true && profiled["consent_enabled"] as? Bool == true)
        let snapshot = try #require(await loop.state.modelAutopilot)
        #expect(snapshot.plannable == false)
        #expect(snapshot.unplannableReason == ModelAutopilotUnplannableReason.shippingProfile.rawValue)
        // Registration carries the same object.
        let config = await loop.loopConfig
        let registration = try CoordinatorClientCodec.encodeRegistration(from: .init(
            url: config.coordinatorURL, hardware: config.hardware, models: config.models, backendName: "mlx-swift"),
            modelAutopilot: snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: registration) as? [String: Any])
        let registered = try #require(object["model_autopilot"] as? [String: Any])
        #expect(registered["plannable"] as? Bool == false)
        #expect(registered["unplannable_reason"] as? String == "shipping_profile")

        await loop.setAppliedShippingProfileForTesting(SDKFeatureDefaults.AppliedShippingProfile(
            name: "Qwen4-35B-A3B, Apple M5 Ultra", model: "target", settings: [:]))
        #expect(await loop.autopilotPlannable, "operator values kept every setting: nothing is limited")
        let kept = try await Self.encodedSnapshot(loop)
        #expect(kept["plannable"] == nil && kept["unplannable_reason"] == nil)
        await loop.setAppliedShippingProfileForTesting(nil)
        let cleared = try await Self.encodedSnapshot(loop)
        #expect(cleared["plannable"] == nil && cleared["unplannable_reason"] == nil)
    }

    /// Without consent the profile still refuses other models, but the snapshot carries no planning field, as it
    /// carries no other field beyond protocol 3.
    @Test(arguments: [(false, true), (true, false)])
    func aProfiledMacWithoutConsentSendsNoPlanningField(enabled: Bool, consentRecorded: Bool) async throws {
        let loop = try await autopilotTestLoop(enabled: enabled, activeControl: false,
                                               consentRecorded: consentRecorded)
        await loop.setAppliedShippingProfileForTesting(.profiled("target"))
        #expect(await loop.autopilotPlannable == false)
        let json = try await Self.encodedSnapshot(loop)
        #expect(json["plannable"] == nil && json["unplannable_reason"] == nil)
        #expect(json["consent_enabled"] as? Bool == false)
        #expect(await loop.state.modelAutopilot?.plannable == nil)
    }

    /// The whole chain, in a child process because `apply` changes the process: the launchd A3B job's profile, or
    /// none with `DARKBLOOM_QWEN4_SHIPPING_PROFILE=0`, then a consented provider's snapshot.
    @Test func theOffSwitchLeavesAConsentedMacPlannable() async {
        await #expect(processExitsWith: .success) {
            try await AutopilotShippingProfileTests.snapshotAfterApply(off: true)
        }
        await #expect(processExitsWith: .success) {
            try await AutopilotShippingProfileTests.snapshotAfterApply(off: false)
        }
    }

    static func snapshotAfterApply(off: Bool) async throws {
        let profile = ShippingProfileServedModelsTests.profile(ShippingProfileServedModelsTests.network,
            environment: off ? [SDKFeatureDefaults.shippingProfileKey: "0"] : [:])
        #expect((profile == nil) == off)
        SDKFeatureDefaults.apply(onByDefault: [], environment: [:], shippingProfile: profile)
        let loop = try await autopilotTestLoop(enabled: true)
        let json = try await encodedSnapshot(loop)
        #expect(json["plannable"] as? Bool == (off ? nil : false))
        #expect(json["unplannable_reason"] as? String == (off ? nil : "shipping_profile"))
        #expect(json["consent_enabled"] as? Bool == true)
    }

    // MARK: - Refused before any unload

    /// A load-only operation and a replace that would first unload the profiled model, both for another model.
    @Test(.timeLimit(.minutes(1)), arguments: [[], [UnreclaimableLoadMemoryFixture.superID]])
    func anOperationForAnotherModelIsRefusedBeforeItChangesAnything(victims: [String]) async throws {
        let fixture = try await Self.profiledSuper()
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        let recorder = AutopilotRecorder()
        let command = Self.operation("op-other", load: Fixture.glmID, unload: victims,
                                     residents: [Fixture.gemmaID, Fixture.superID])
        await fixture.withModelCache { await loop.handleModelAutopilot(command, send: SendHandle(recorder.append)) }

        // One terminal answer, no `started`: the operation never took residency.
        #expect(recorder.statuses.map(\.status) == [.failed])
        let failure = try #require(recorder.statuses.last)
        #expect(failure.error == Self.code)
        #expect(failure.detail == nil)
        #expect(failure.modelAutopilot.lastCommandStatus == .failed)
        #expect(await loop.autopilotCommand == nil)
        #expect(await loop.autopilotTask == nil)
        #expect(await loop.state.refusingNewWork == false)
        // Nothing unloaded, published, reserved, hashed or loaded.
        #expect(fixture.shutdownCalls(Fixture.superID) == 0 && fixture.shutdownCalls(Fixture.gemmaID) == 0)
        #expect(await loop.modelLoadingResidentIDs() == [Fixture.gemmaID, Fixture.superID])
        #expect(await loop.isModelAdvertised(Fixture.glmID) == false)
        #expect(await loop.outstandingKVReservationBytesForTesting() == 0)
        #expect(await loop.modelLoadingLastLoadError() == nil, "the load path was reached")
        #expect(await loop.modelLoadingInFlightIDs().isEmpty)
        #expect(await loop.selectedModelRecovery.isEmpty, "a victim left residency")

        // A replay answers the same.
        await loop.handleModelAutopilot(command, send: SendHandle(recorder.append))
        #expect(recorder.statuses.last?.error == Self.code)
        #expect(fixture.shutdownCalls(Fixture.superID) == 0)
    }

    /// A replace for the profiled model itself is the profile's own model: it runs, and the Mac keeps serving it.
    @Test(.timeLimit(.minutes(1)))
    func aReplaceForTheProfiledModelRuns() async throws {
        let fixture = try await Fixture.make(glm: .autopilotInventory)
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await fixture.install(Fixture.superID, idleFor: .seconds(3_600))
        await loop.ageAutopilotResidentsForTesting()
        await loop.activateAutopilotForTesting()
        await loop.setProductionServesForTesting { nil }
        await loop.setAppliedShippingProfileForTesting(.profiled(Fixture.glmID))
        let status = try #require(await fixture.withModelCache {
            await loop.runAutopilotCommandForTesting(Self.operation("op-profiled", load: Fixture.glmID,
                unload: [Fixture.superID], residents: [Fixture.gemmaID, Fixture.glmID, Fixture.superID]))
        })
        #expect(status.status == .succeeded, "\(status.error ?? "")")
        #expect(fixture.shutdownCalls(Fixture.superID) == 1)
        #expect(fixture.shutdownCalls(Fixture.glmID) == 0)
        #expect(await loop.modelLoadingResidentIDs() == [Fixture.gemmaID, Fixture.glmID])
        #expect(await loop.isModelAdvertised(Fixture.glmID))
    }

    // MARK: - Status codes

    /// A failed status reports the bare closed code. `InferenceError` has no description of its own, so a code
    /// the load path throws in it used to reach the coordinator as Swift's generic sentence.
    @Test func aStatusReportsTheBareCode() {
        for code in ["provider_draining", "expired_command", "model_not_selected", "model_not_cached",
                     "model_inventory_changed", "autopilot_activation_reserve"] {
            #expect(ProviderLoop.statusErrorCode(for: InferenceError.modelLoadFailed(code)) == code)
        }
        let refusal = ShippingProfileLoadRefusal(reason: "'x' does not load in this process")
        #expect(ProviderLoop.statusErrorCode(for: refusal) == Self.code)
        // Free text never becomes the status: it keeps the description, which carries none of it.
        for error in [InferenceError.modelLoadFailed("Insufficient memory (1.0 GB free, need 2.0 GB)"),
                      InferenceError.modelLoadFailed("model autopilot placement in progress"),
                      InferenceError.modelLoadFailed("Model_Upper"), InferenceError.modelLoadFailed(""),
                      InferenceError.generationFailed("provider_draining")] {
            let reported = ProviderLoop.statusErrorCode(for: error)
            #expect(reported == error.localizedDescription, "\(error)")
            #expect(!reported.contains("Insufficient") && !reported.contains("placement"), "\(error)")
        }
    }

    /// Through the operation: an update drain that begins while the victim unloads fails the target's
    /// preparation with `provider_draining`, reported as that code.
    @Test(.timeLimit(.minutes(1)))
    func aCodeThrownDuringTheOperationIsReportedBare() async throws {
        let fixture = try await Fixture.make(glm: .autopilotInventory, resident: [Fixture.gemmaID])
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await fixture.install(Fixture.superID, idleFor: .seconds(3_600))
        await loop.ageAutopilotResidentsForTesting()
        await loop.activateAutopilotForTesting()
        fixture.duringNextShutdown(of: Fixture.superID) { await loop.beginServingDrain(owner: .lifecycle) }
        let status = try #require(await fixture.withModelCache {
            await loop.runAutopilotCommandForTesting(Self.operation("op-drain", load: Fixture.glmID,
                unload: [Fixture.superID], residents: [Fixture.gemmaID, Fixture.superID]))
        })
        #expect(status.status == .failed)
        #expect(status.error == "provider_draining")
        #expect(fixture.shutdownCalls(Fixture.superID) == 1)
    }
}
