import Foundation
import Hummingbird
import Testing
@testable import ProviderCore

/// Every other path that loads a model in a process that applied a shipping profile at start: a coordinator
/// `load_model` and a local request report `model_load_refused_profile`, and a desired build and the selected-model
/// recovery leave the served model alone. Autopilot operations are in `AutopilotShippingProfileTests`. The scripted
/// 256 GB machine of `UnreclaimableLoadMemoryFixture` stands in, Gemma playing the profiled A3B; no weights load.
@Suite("Shipping-profile refusal on every load path", .serialized)
struct ShippingProfileRefusalSurfaceTests {
    private typealias Fixture = UnreclaimableLoadMemoryFixture
    static let code = "model_load_refused_profile"

    /// Gemma and GLM resident, Super cold and ordinary; Gemma is the profiled model.
    private static func profiledGemma() async throws -> Fixture {
        let fixture = try await Fixture.make(glm: .autopilotInventory)
        await fixture.loop.setProductionServesForTesting { nil }
        await fixture.loop.setAppliedShippingProfileForTesting(.profiled(Fixture.gemmaID))
        return fixture
    }

    @Test(.timeLimit(.minutes(1)))
    func aCoordinatorLoadForAnotherModelIsRefusedBeforeItStarts() async throws {
        let fixture = try await Self.profiledGemma()
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        let replies = AutopilotRecorder()
        await fixture.withModelCache {
            await loop.handleLoadModelRequest(modelId: Fixture.superID, send: SendHandle(replies.append))
        }
        #expect(replies.legacyStatuses == [.failed])
        #expect(replies.legacyErrors == [Self.code])
        #expect(await loop.preloadTasks.isEmpty)
        #expect(fixture.superLoads.value == 0)
        #expect(fixture.shutdownCalls(Fixture.gemmaID) == 0 && fixture.shutdownCalls(Fixture.glmID) == 0)

        // The profiled model itself is served as before.
        await loop.handleLoadModelRequest(modelId: Fixture.gemmaID, send: SendHandle(replies.append))
        #expect(replies.legacyStatuses.last == .succeeded)
    }

    /// The load guard's refusal on the local API: a 503 whose `code` is the closed code and whose message is the
    /// refusal's words, which name keys and never their values.
    @Test(.timeLimit(.minutes(1)))
    func aLocalRequestForAnotherModelGetsACodedServiceUnavailable() async throws {
        let fixture = try await Self.profiledGemma()
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        let outcome: (any Error)? = await fixture.withModelCache {
            do {
                _ = try await loop.acquireModelForLocal(Fixture.superID, managedSuper: true)
                return nil
            } catch {
                return error
            }
        }
        let refusal = try #require(outcome as? ShippingProfileLoadRefusal, "\(String(describing: outcome))")
        let reason = SDKFeatureDefaults.shippingProfileRefusal(
            loading: [Fixture.superID], applied: .profiled(Fixture.gemmaID))
        #expect(refusal.reason == reason)
        #expect(await loop.modelLoadingLastLoadError()?.message == reason)
        #expect(fixture.superLoads.value == 0)
        #expect(fixture.shutdownCalls(Fixture.gemmaID) == 0 && fixture.shutdownCalls(Fixture.glmID) == 0)

        let (status, body) = try await ReasoningEffortLocalAPITests.localAnswer(refusal)
        #expect(status == .serviceUnavailable)
        #expect(body["code"] as? String == Self.code)
        #expect(body["message"] as? String == reason)
        #expect((body["message"] as? String)?.contains("6208") == false)
    }

    /// A desired build the profile refuses is neither fetched nor published, so the served build is never dropped
    /// (dropping it un-advertised the A3B, then idled it out, for a model this process cannot load).
    @Test func aSuccessorTheProfileRefusesNeverDropsTheServedBuild() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let served = "test/profiled-served", successor = "test/profiled-successor"
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(served)])
        await loop.setAppliedShippingProfileForTesting(.profiled(served))
        let sent = OutboundMessages()
        let hash = String(repeating: "b", count: 64)
        for revision in [nil, "rev-2"] {
            // Unpinned (an ID-only prefetch) and pinned to a revision (staged by the revision monitor).
            await loop.reconcileDesiredModelsForTesting(
                [.init(modelName: "alias", desiredBuild: successor, previousBuild: served, revision: revision,
                       aggregateSHA256: revision.map { _ in hash })],
                send: SendHandle(sent.append))
            #expect(sent.count == 0, "a prefetch of the successor started")
            #expect(await loop.desiredTargetsForTesting().isEmpty, "the successor is a target to fetch or stage")
            #expect(await loop.desiredSwapDropForTesting(successor) == nil)
            #expect(await loop.isModelAdvertised(served))
        }

        // A verification that lands anyway (an explicit prefetch, or one started before): not advertised, and the
        // served build stays.
        await loop.setDesiredSwapDropForTesting(successor, previous: served)
        let published = await loop.publishVerifiedPrefetch(
            modelId: successor, verifiedArtifact: (ModelLoadingFixtures.model(successor, weightHash: hash), hash))
        #expect(published == false)
        #expect(await loop.isModelAdvertised(successor) == false)
        #expect(await loop.isModelAdvertised(served))
        #expect(await loop.desiredSwapDropForTesting(successor) == nil)
    }

    /// The recovery evicts before it loads: for a model the profile refuses it evicts nothing and stops waiting.
    @Test(.timeLimit(.minutes(1)))
    func recoveryEvictsNothingForAModelTheProfileRefuses() async throws {
        let fixture = try await Fixture.superWaitingBehindAdoptedGLM()
        defer { Task { await fixture.remove() } }
        let loop = fixture.loop
        await loop.setAppliedShippingProfileForTesting(.profiled(Fixture.gemmaID))
        await checkSelectedModelRecovery(loop, at: .now)
        #expect(fixture.shutdownCalls(Fixture.glmID) == 0)
        #expect(fixture.shutdownCalls(Fixture.gemmaID) == 0)
        #expect(await loop.modelLoadingResidentIDs() == [Fixture.gemmaID, Fixture.glmID])
        #expect(await loop.selectedModelRecovery.isEmpty)
    }
}

private final class OutboundMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [OutboundMessage] = []
    func append(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
    var count: Int { lock.withLock { messages.count } }
}

private extension ProviderLoop {
    func setDesiredSwapDropForTesting(_ desired: String, previous: String) { desiredSwapDrop[desired] = previous }
    func desiredSwapDropForTesting(_ desired: String) -> String? { desiredSwapDrop[desired] }
    /// Desired builds to fetch, and those pinned to a revision the monitor stages.
    func desiredTargetsForTesting() -> Set<String> { desiredPrefetchTargets.union(desiredModelRevisions.keys) }
}
