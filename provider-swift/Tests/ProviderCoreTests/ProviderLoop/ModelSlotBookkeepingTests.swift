import Foundation
import Testing

@testable import ProviderCore

/// Slot bookkeeping around model unload, warm-model state, and the weight
/// hash records the loader keeps. Stub slots only; no model weights.
@Suite("Model slot bookkeeping")
struct ModelSlotBookkeepingTests {

    // MARK: - unloadModel

    @Test("unloading a model that is not loaded returns false")
    func unloadOfAbsentModelReturnsFalse() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)

        #expect(await loop.unloadModel("test/never-loaded") == false)
        #expect(await loop.unloadModel("test/never-loaded", forEviction: true) == false)
    }

    @Test("eviction skips a model with a live request and keeps its slot")
    func evictionSkipsBusyModel() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/busy-model"
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        let stub = makeInertStubBridge(modelId: id)
        await loop.modelLoadingInstallSlot(id, bridge: stub.bridge)
        await loop.modelLoadingSetRequest("request-1", model: id)

        #expect(await loop.unloadModel(id, forEviction: true) == false)
        #expect(await loop.modelLoadingResidentIDs() == [id])
        #expect(stub.engine.shutdownCalls == 0)
    }

    @Test("a model that is already unloading is not unloaded twice")
    func unloadInProgressReturnsFalse() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/already-unloading"
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        let stub = makeInertStubBridge(modelId: id)
        await loop.modelLoadingInstallSlot(id, bridge: stub.bridge)
        await loop.modelLoadingMarkUnloading(id)

        #expect(await loop.unloadModel(id) == false)
        #expect(await loop.modelLoadingResidentIDs() == [id])
        #expect(stub.engine.shutdownCalls == 0)
        await loop.modelLoadingFinishUnloading(id)
    }

    @Test("unload stops the engine, drops the slot, and persists the remaining set")
    func unloadDropsSlotAndPersists() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        let first = makeInertStubBridge(modelId: "test/unload-a")
        let second = makeInertStubBridge(modelId: "test/unload-b")
        await loop.modelLoadingInstallSlot("test/unload-a", bridge: first.bridge)
        await loop.modelLoadingInstallSlot("test/unload-b", bridge: second.bridge)

        #expect(await loop.unloadModel("test/unload-a") == true)

        #expect(first.engine.shutdownCalls == 1)
        #expect(second.engine.shutdownCalls == 0)
        #expect(await loop.modelLoadingResidentIDs() == ["test/unload-b"])
        #expect(await loop.modelLoadingWarmState().warmModels == ["test/unload-b"])
        #expect(LoadedModelsStore.read(from: sandbox.loadedModelsFile) == ["test/unload-b"])
        #expect(await loop.modelLoadingHasQwen4RetirementWindow() == false)
    }

    @Test("an unload during shutdown keeps the persisted serving set")
    func shutdownUnloadKeepsPersistedSet() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
        let first = makeInertStubBridge(modelId: "test/keep-a")
        let second = makeInertStubBridge(modelId: "test/keep-b")
        await loop.modelLoadingInstallSlot("test/keep-a", bridge: first.bridge)
        await loop.modelLoadingInstallSlot("test/keep-b", bridge: second.bridge)
        await loop.persistLoadedModelSetForTesting()
        await loop.beginShutdownForTesting()

        #expect(await loop.unloadModel("test/keep-a") == true)

        #expect(first.engine.shutdownCalls == 1)
        #expect(await loop.modelLoadingResidentIDs() == ["test/keep-b"])
        #expect(LoadedModelsStore.read(from: sandbox.loadedModelsFile) == ["test/keep-a", "test/keep-b"])
    }

    @Test("unloading a native Qwen4 model opens the memory retirement window")
    func qwen4UnloadOpensRetirementWindow() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/qwen4-unload"
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        await loop.modelLoadingAdvertise(ModelLoadingFixtures.model(id, modelType: "qwen4_exp"))
        let stub = makeInertStubBridge(modelId: id)
        await loop.modelLoadingInstallSlot(id, bridge: stub.bridge, modelType: "qwen4_exp")
        #expect(await loop.modelLoadingHasQwen4RetirementWindow() == false)

        #expect(await loop.unloadModel(id) == true)

        #expect(await loop.modelLoadingHasQwen4RetirementWindow())
        #expect(stub.engine.shutdownCalls == 1)
        #expect(await loop.modelLoadingResidentIDs().isEmpty)
    }

    // MARK: - Warm-model state

    @Test("the current model is the one with a live request, else the most recently used")
    func currentModelPrefersLiveRequest() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        let older = makeInertStubBridge(modelId: "test/warm-older")
        let newer = makeInertStubBridge(modelId: "test/warm-newer")
        await loop.modelLoadingInstallSlot(
            "test/warm-older", bridge: older.bridge,
            lastInferenceAt: ContinuousClock.now.advanced(by: .seconds(-60)), verifiedDigest: "hash-older")
        await loop.modelLoadingInstallSlot("test/warm-newer", bridge: newer.bridge)
        // The registration value never stands in for a slot digest.
        await loop.modelLoadingSetLiveHash("test/warm-newer", "registered-newer")

        await loop.syncWarmModelState()
        #expect(await loop.modelLoadingWarmState() == ModelLoadingWarmState(
            warmModels: ["test/warm-newer", "test/warm-older"],
            currentModel: "test/warm-newer",
            currentModelHash: nil))

        await loop.modelLoadingSetRequest("request-older", model: "test/warm-older")
        await loop.syncWarmModelState()
        #expect(await loop.modelLoadingWarmState() == ModelLoadingWarmState(
            warmModels: ["test/warm-newer", "test/warm-older"],
            currentModel: "test/warm-older",
            currentModelHash: "hash-older"))
    }

    @Test("warm state is empty when no slot is loaded or the only slot is unloading")
    func warmStateClearsWithoutSlots() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/warm-unloading"
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)

        await loop.syncWarmModelState()
        #expect(await loop.modelLoadingWarmState() == ModelLoadingWarmState(
            warmModels: [], currentModel: nil, currentModelHash: nil))

        let stub = makeInertStubBridge(modelId: id)
        await loop.modelLoadingInstallSlot(id, bridge: stub.bridge)
        await loop.modelLoadingSetLiveHash(id, "hash-unloading")
        await loop.syncWarmModelState()
        #expect(await loop.modelLoadingWarmState().currentModel == id)

        await loop.modelLoadingMarkUnloading(id)
        await loop.syncWarmModelState()
        #expect(await loop.modelLoadingWarmState() == ModelLoadingWarmState(
            warmModels: [], currentModel: nil, currentModelHash: nil))
        await loop.modelLoadingFinishUnloading(id)
    }

    @Test("challenge hashes are installed slots' verified digests, never registration values")
    func challengeHashesComeFromSlots() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox)
        await loop.modelLoadingInstallSlot(
            "test/hash-known", bridge: makeInertStubBridge(modelId: "test/hash-known").bridge,
            lastInferenceAt: ContinuousClock.now.advanced(by: .seconds(-60)), verifiedDigest: "slot-known")
        await loop.modelLoadingInstallSlot(
            "test/hash-unknown", bridge: makeInertStubBridge(modelId: "test/hash-unknown").bridge,
            lastInferenceAt: ContinuousClock.now.advanced(by: .seconds(-30)))
        await loop.modelLoadingInstallSlot(
            "test/hash-unloading", bridge: makeInertStubBridge(modelId: "test/hash-unloading").bridge,
            verifiedDigest: "slot-unloading")
        for id in ["test/hash-known", "test/hash-unknown", "test/hash-unloading"] {
            await loop.modelLoadingSetLiveHash(id, "registered-\(id)")
        }
        await loop.modelLoadingSetRequest("request-known", model: "test/hash-known")
        await loop.syncWarmModelState()
        #expect(await loop.challengeModelHashes().active == "slot-known")

        await loop.modelLoadingMarkUnloading("test/hash-unloading")
        let hashes = await loop.challengeModelHashes()
        #expect(hashes.active == "slot-known")
        #expect(hashes.perModel == [
            "test/hash-known": "slot-known",
            "test/hash-unknown": "",
        ])
        await loop.modelLoadingFinishUnloading("test/hash-unloading")

        // A current model without a verified digest signs none.
        await loop.modelLoadingSetRequest("request-known", model: nil)
        await loop.modelLoadingSetRequest("request-unknown", model: "test/hash-unknown")
        await loop.syncWarmModelState()
        #expect(await loop.challengeModelHashes().active == nil)
    }

    @Test("a signed challenge answer carries the slot's verified digest, and unload drops it")
    func signedChallengeCarriesSlotDigest() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let signer = ServeLoopTestSigner()
        let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox, attestationSigner: signer)
        let id = "test/signed-digest"
        await loop.modelLoadingInstallSlot(
            id, bridge: makeInertStubBridge(modelId: id).bridge, verifiedDigest: "slot-digest")
        await loop.modelLoadingSetLiveHash(id, "registered-digest")
        await loop.modelLoadingSetRequest("request", model: id)
        await loop.syncWarmModelState()

        let loaded = try await answerSignedChallenge(loop, signer: signer, fill: 7)
        #expect(loaded.activeModelHash == "slot-digest")
        #expect(loaded.modelHashes == [id: "slot-digest"])

        await loop.modelLoadingSetRequest("request", model: nil)
        #expect(await loop.unloadModel(id))
        let unloaded = try await answerSignedChallenge(loop, signer: signer, fill: 8)
        #expect(unloaded.activeModelHash == nil)
        #expect(unloaded.modelHashes.isEmpty)
        #expect(await loop.liveModelHashForTesting(id) == "registered-digest")
    }

    // MARK: - Weight hash records

    @Test("publishing a verified hash updates only the registration value")
    func publishNewHash() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/publish-hash"
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(id)], modelHashes: [id: "hash-old"])

        await loop.publishWeightHash(modelId: id, hash: "hash-new")

        #expect(await loop.liveModelHashForTesting(id) == "hash-new")
        // The startup record is separate from the live record.
        #expect(await loop.modelHashForTesting(id) == "hash-old")
    }

    @Test("marking a hash unavailable clears every record and stays cleared on repeat")
    func markHashUnavailableClearsRecords() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/hash-unavailable"
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(id, weightHash: "hash-old")],
            modelHashes: [id: "hash-old"])
        #expect(await loop.advertisedModelWeightHashForTesting(id) == "hash-old")

        await loop.markWeightHashUnavailable(modelId: id)
        #expect(await loop.liveModelHashForTesting(id) == nil)
        #expect(await loop.modelHashForTesting(id) == nil)
        #expect(await loop.advertisedModelWeightHashForTesting(id) == nil)
        #expect(await loop.isModelAdvertised(id))

        // No previous value: the second call takes the "nothing to remove" path.
        await loop.markWeightHashUnavailable(modelId: id)
        #expect(await loop.liveModelHashForTesting(id) == nil)
        #expect(await loop.isModelAdvertised(id))
    }

    @Test("a hash capture that ends during shutdown throws CancellationError")
    func hashCaptureDuringShutdownCancels() async throws {
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let id = "test/hash-shutdown"
        let directory = try sandbox.makeSnapshot("hash-shutdown")
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox, models: [ModelLoadingFixtures.model(id)])
        await loop.beginShutdownForTesting()

        await #expect(throws: CancellationError.self) {
            _ = try await loop.readVerifiedWeights(modelId: id, modelPath: directory)
        }
        #expect(await loop.liveModelHashForTesting(id) == nil)
    }

    @Test("load hash decision: equal, different and missing reads")
    func loadHashDecision() {
        #expect(ProviderLoop.loadWeightHashDecision(
            preLoadHash: "abc", postLoadHash: "abc") == .matched("abc"))
        #expect(ProviderLoop.loadWeightHashDecision(
            preLoadHash: " abc\n", postLoadHash: "abc") == .matched("abc"))
        #expect(ProviderLoop.loadWeightHashDecision(
            preLoadHash: "abc", postLoadHash: "def") == .changed)
        #expect(ProviderLoop.loadWeightHashDecision(
            preLoadHash: nil, postLoadHash: "abc") == .unavailable)
        #expect(ProviderLoop.loadWeightHashDecision(
            preLoadHash: "abc", postLoadHash: nil) == .unavailable)
        #expect(ProviderLoop.loadWeightHashDecision(
            preLoadHash: "abc", postLoadHash: "   ") == .unavailable)
    }
}

/// Answer one current challenge and return what was sent, after checking
/// that its status signature covers the reported model hashes.
private func answerSignedChallenge(
    _ loop: ProviderLoop, signer: ServeLoopTestSigner, fill: UInt8
) async throws -> AttestationResponsePayload {
    let sent = SentChallengeResponses()
    let nonce = MockCoordinator.challengeNonce(fill)
    let timestamp = MockCoordinator.challengeTimestamp()
    await loop.handleAttestationChallenge(
        nonce: nonce, timestamp: timestamp, signingProtocol: 1, send: SendHandle { sent.record($0) })
    let response = try #require(sent.responses.first)
    let status = try StatusCanonical.build(StatusCanonicalInput(
        nonce: nonce, timestamp: timestamp, rdmaDisabled: response.rdmaDisabled,
        sipEnabled: response.sipEnabled, secureBootEnabled: response.secureBootEnabled,
        binaryHash: response.binaryHash, activeModelHash: response.activeModelHash,
        templateHashes: response.templateHashes, modelHashes: response.modelHashes))
    let signature = try #require(response.statusSignature.flatMap { Data(base64Encoded: $0) })
    let key = try #require(Data(base64Encoded: signer.publicKeyBase64))
    #expect(SecureEnclaveIdentity.verify(
        signature: signature, for: Data("darkbloom-attestation-status-v1\0".utf8) + status, publicKey: key))
    return response
}

private final class SentChallengeResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [AttestationResponsePayload] = []
    var responses: [AttestationResponsePayload] { lock.withLock { sent } }
    func record(_ message: OutboundMessage) {
        guard case .attestationResponse(let response) = message else { return }
        lock.withLock { sent.append(response) }
    }
}
