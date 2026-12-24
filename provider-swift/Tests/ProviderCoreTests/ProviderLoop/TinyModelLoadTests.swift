import Foundation
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

// The provider loop loads a tiny synthetic model through the real loader:
// path lookup in the model cache, weight hash, config and weights, tokenizer,
// sizing, the real CBv2 engine and slot install. The KV budget's memory sample
// is scripted (ScriptedProviderMemory). The load admission and the two
// measured headroom checks after the load read that sample, so the result
// does not depend on the free memory of the machine.

extension TinyModelLoadTests {
    @Suite("Provider loop")
    struct ProviderLoopCases {
        @Test("Load, reuse, serve one request and unload a tiny model")
        func loadServeAndUnload() async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint()
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let snapshot = try checkpoint.resolvedSnapshot()
                let info = try checkpoint.scannedModelInfo()
                #expect(info.modelType == TinyModelCheckpoint.modelType)
                let loop = try await ModelLoadingFixtures.makeLoop(sandbox: sandbox, models: [info])
                try await ModelLoadingFixtures.publishCatalogManifests([modelID: snapshot], on: loop)
                await loop.setLoadedModelsFileForTesting(sandbox.loadedModelsFile)
                #expect(await loop.isModelAdvertised(modelID))
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                #expect(await loop.liveModelHashForTesting(modelID) == nil)

                try await loop.ensureModelLoaded(modelId: modelID)

                // Slot state.
                #expect(await loop.modelLoadingResidentIDs() == [modelID])
                let bridge = try #require(await loop.slotBridgeForTesting(modelId: modelID))
                let sizing = try #require(await loop.slotSizingForTesting(modelId: modelID))
                #expect(sizing.weightsBytes == checkpoint.weightBytes)
                #expect(sizing.maxContextLength == TinyModelCheckpoint.maxContextLength)
                #expect(sizing.fp16KVBytesPerToken > 0)
                let facts = try #require(await loop.tinyModelSlotFacts(modelID))
                #expect(facts.modelType == TinyModelCheckpoint.modelType)
                #expect(!facts.isVLM)
                #expect(facts.tokenizer.inner.encode(text: TinyGeneration.prompt, addSpecialTokens: false)
                    == TinyGeneration.promptTokenIDs)

                // The advertised model list does not change.
                #expect(await loop.advertisedModelCount() == 1)
                #expect(await loop.isModelAdvertised(modelID))

                // Weight hash capture: the hash of the bytes on disk, published
                // as the live hash, the slot identity, both signed challenge
                // fields and the warm state.
                let expectedHash = try #require(WeightHasher.computeHash(snapshotDir: snapshot, modelID: modelID))
                #expect(await loop.liveModelHashForTesting(modelID) == expectedHash)
                #expect(facts.modelArtifactSHA256 == expectedHash)
                #expect(facts.cacheEligibleWeightHash == nil)
                #expect(await loop.loadedModelHashesSnapshotForTesting() == [modelID: expectedHash])
                let signed = await loop.challengeModelHashes()
                #expect(signed.active == expectedHash)
                #expect(signed.perModel == [modelID: expectedHash])
                #expect(await loop.modelLoadingWarmState() == ModelLoadingWarmState(
                    warmModels: [modelID], currentModel: modelID, currentModelHash: expectedHash))

                // Load bookkeeping: the gate is open, no load is in flight, the
                // pending-load reservation is gone, the serving set is saved and
                // the heartbeat capacity lists the idle slot.
                #expect(!(await loop.modelLoadingIsLoadingAny()))
                #expect(await loop.modelLoadingInFlightIDs().isEmpty)
                #expect(await loop.modelLoadingLoadGateWaiterCount() == 0)
                #expect(await loop.modelLoadingLastLoadError() == nil)
                #expect(await loop.outstandingKVReservationBytesForTesting() == 0)
                #expect(LoadedModelsStore.read(from: sandbox.loadedModelsFile) == [modelID])
                let capacity = try #require(await loop.backendCapacityForTesting())
                #expect(capacity.slots.map(\.model) == [modelID])
                #expect(capacity.slots.first?.state == "idle")

                // A second load of the same model returns the resident slot.
                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(await loop.slotBridgeForTesting(modelId: modelID) === bridge)
                #expect(await loop.modelLoadingResidentIDs() == [modelID])

                // One short request runs through the real engine.
                let generation = await TinyGeneration.run(bridge: bridge, modelID: modelID)
                generation.check()
                // The request gives its KV reservation back when it ends.
                #expect(await modelLoadingWaitUntil {
                    await loop.outstandingKVReservationBytesForTesting() == 0
                })

                // Unload removes the slot, the warm state and the saved entry,
                // and keeps the model advertised.
                #expect(await loop.unloadModel(modelID))
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                #expect(await loop.slotBridgeForTesting(modelId: modelID) == nil)
                #expect(await loop.modelLoadingWarmState() == ModelLoadingWarmState(
                    warmModels: [], currentModel: nil, currentModelHash: nil))
                #expect(await loop.loadedModelHashesSnapshotForTesting().isEmpty)
                #expect(await loop.challengeModelHashes().active == nil)
                // The registration value stays for cold routing.
                #expect(await loop.liveModelHashForTesting(modelID) == expectedHash)
                #expect(LoadedModelsStore.read(from: sandbox.loadedModelsFile).isEmpty)
                #expect(await loop.isModelAdvertised(modelID))
                #expect(!(await loop.unloadModel(modelID)))
            }
        }

        @Test("A cold load and a reload each read and verify the full weights once")
        func reloadReverifiesUnchangedWeights() async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 11)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let (loop, expectedHash) = try await registeredLoop(checkpoint, sandbox: sandbox)
                let reads = WeightReadCounter()
                await loop.setLoadWeightReaderForTesting { directory, _ in
                    reads.increment()
                    return VerifiedWeightFiles.read(snapshotDir: directory)
                }

                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(reads.value == 1)
                #expect(await loop.hasVerifiedWeightFilesForTesting(modelID))
                let firstBridge = try #require(await loop.slotBridgeForTesting(modelId: modelID))
                #expect(await loop.unloadModel(modelID))

                // Unchanged files: the reload reads every byte again and installs
                // a new engine with the same digest.
                #expect(!(await loop.hasVerifiedWeightFilesForTesting(modelID)))
                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(reads.value == 2)
                let secondBridge = try #require(await loop.slotBridgeForTesting(modelId: modelID))
                #expect(secondBridge !== firstBridge)
                #expect(await loop.liveModelHashForTesting(modelID) == expectedHash)
                let facts = try #require(await loop.tinyModelSlotFacts(modelID))
                #expect(facts.modelArtifactSHA256 == expectedHash)
                let signed = await loop.challengeModelHashes()
                #expect(signed.active == expectedHash)
                #expect(signed.perModel == [modelID: expectedHash])

                #expect(await loop.unloadModel(modelID))
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
            }
        }

        @Test("A reload after a same-size weight edit with its time restored fails verification")
        func reloadRefusesEditedWeights() async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 13)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let (loop, expectedHash) = try await registeredLoop(checkpoint, sandbox: sandbox)
                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(await loop.challengeModelHashes().perModel == [modelID: expectedHash])
                #expect(await loop.unloadModel(modelID))

                // Same name, size and modification time; one byte differs.
                let weights = try checkpoint.resolvedSnapshot().appendingPathComponent("model.safetensors")
                let original = try Data(contentsOf: weights)
                var edited = original
                edited[edited.count - 1] ^= 0x01
                try ModelLoadingFixtures.rewriteKeepingSizeAndTime(weights, with: edited)

                // The reload fails through the ordinary load failure: no slot,
                // nothing signed, the gate open, and the registration value kept.
                do {
                    try await loop.ensureModelLoaded(modelId: modelID)
                    Issue.record("a reload of edited weights installed a slot")
                } catch {
                    #expect(ProviderLoop.loadErrorStatusCode(for: error) == 503)
                }
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                let signed = await loop.challengeModelHashes()
                #expect(signed.active == nil)
                #expect(signed.perModel.isEmpty)
                #expect(await loop.modelLoadingLastLoadError()?.model == modelID)
                #expect(await loop.liveModelHashForTesting(modelID) == expectedHash)
                #expect(!(await loop.modelLoadingIsLoadingAny()))
                #expect(await loop.modelLoadingInFlightIDs().isEmpty)
                #expect(await loop.outstandingKVReservationBytesForTesting() == 0)

                // With the original bytes back, the next load verifies and serves.
                try original.write(to: weights)
                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(await loop.challengeModelHashes().perModel == [modelID: expectedHash])
                #expect(await loop.unloadModel(modelID))
            }
        }

        @Test("Weights changed after the verified read fail the load that reads them")
        func editAfterTheVerifiedReadFailsTheLoad() async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 17)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let weights = try checkpoint.resolvedSnapshot().appendingPathComponent("model.safetensors")
                let original = try Data(contentsOf: weights)
                // Between the verified read and the container load, once: one
                // tensor byte differs, with the same name, size and time.
                let edits = WeightReadCounter()
                let (loop, expectedHash) = try await registeredLoop(checkpoint, sandbox: sandbox) { _ in
                    guard edits.value == 0 else { return }
                    edits.increment()
                    var edited = original
                    edited[edited.count - 1] ^= 0x01
                    try? ModelLoadingFixtures.rewriteKeepingSizeAndTime(weights, with: edited)
                }

                // The read before the edit matched the accepted digest; the
                // load reads the edited bytes only through it, and fails
                // through the ordinary load failure.
                do {
                    try await loop.ensureModelLoaded(modelId: modelID)
                    Issue.record("a load of weights edited after their verified read installed a slot")
                } catch {
                    #expect(ProviderLoop.loadErrorStatusCode(for: error) == 503)
                }
                #expect(edits.value == 1)
                #expect(await loop.modelLoadingResidentIDs().isEmpty)
                #expect(!(await loop.hasVerifiedWeightFilesForTesting(modelID)))
                let signed = await loop.challengeModelHashes()
                #expect(signed.active == nil)
                #expect(signed.perModel.isEmpty)
                #expect(await loop.modelLoadingLastLoadError()?.model == modelID)
                #expect(!(await loop.modelLoadingIsLoadingAny()))
                #expect(await loop.outstandingKVReservationBytesForTesting() == 0)

                // The edited bytes no longer match the accepted digest: the
                // next load refuses them before loading anything.
                await #expect(throws: (any Error).self) {
                    try await loop.ensureModelLoaded(modelId: modelID)
                }

                // With the original bytes back, the next load verifies and serves.
                try original.write(to: weights)
                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(await loop.challengeModelHashes().perModel == [modelID: expectedHash])
                #expect(await loop.hasVerifiedWeightFilesForTesting(modelID))
                #expect(await loop.unloadModel(modelID))
                #expect(!(await loop.hasVerifiedWeightFilesForTesting(modelID)))
            }
        }

        /// The read ran beside another model's load. This one reads the files
        /// no second time, checks the same digest and serves; with one byte
        /// changed since the early read it fails as after its own read.
        @Test("A load takes the startup's early read and refuses a byte changed after it", arguments: [false, true])
        func aLoadChecksItsWeightsAgainstTheEarlyRead(edited: Bool) async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 19)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let snapshot = try checkpoint.resolvedSnapshot()
                let weights = snapshot.appendingPathComponent("model.safetensors")
                let (loop, expectedHash) = try await registeredLoop(checkpoint, sandbox: sandbox)
                let (early, own) = (WeightReadCounter(), WeightReadCounter())
                await loop.setLoadWeightReaderForTesting { directory, _ in
                    own.increment()
                    return VerifiedWeightFiles.read(snapshotDir: directory)
                }
                let reading = StartupWeightReading(environment: [
                    StartupWeightReading.earlyReadKey: "1", StartupWeightReading.manyReadersKey: "1",
                ])
                defer { reading.end() }
                await loop.setStartupReadingForTesting(reading)
                let directory = try #require(ModelScanner.resolveLocalPath(modelID: modelID))
                reading.willLoad("before", next: .init(id: modelID, directory: directory), nobodyIsServed: true)
                reading.weightsAreInPlace { directory, _ in
                    early.increment()
                    return VerifiedWeightFiles.read(snapshotDir: directory)
                }
                await Task.detached { reading.waitUntilRead() }.value
                if edited {
                    var bytes = try Data(contentsOf: weights)
                    bytes[bytes.count - 1] ^= 0x01
                    try ModelLoadingFixtures.rewriteKeepingSizeAndTime(weights, with: bytes)
                }
                reading.willLoad(modelID, next: nil, nobodyIsServed: true)
                if edited {
                    await #expect(throws: (any Error).self) { try await loop.ensureModelLoaded(modelId: modelID) }
                    #expect(await loop.modelLoadingResidentIDs().isEmpty)
                    #expect(!(await loop.hasVerifiedWeightFilesForTesting(modelID)))
                } else {
                    try await loop.ensureModelLoaded(modelId: modelID)
                    #expect(await loop.challengeModelHashes().perModel == [modelID: expectedHash])
                    #expect(await loop.unloadModel(modelID))
                }
                #expect(early.value == 1)
                #expect(own.value == 0)
            }
        }

        @Test("A load of the same model that gives up at the gate keeps the gate holder's verified files")
        func aWaiterThatGivesUpKeepsTheLoadersVerifiedFiles() async throws {
            _ = LiveInferenceFixtures.ensureMetallibColocated()
            let checkpoint = try TinyModelCheckpoint(seed: 19)
            defer { checkpoint.remove() }
            let sandbox = try ModelLoadingSandbox()
            defer { sandbox.remove() }

            try await checkpoint.withModelCache {
                let modelID = checkpoint.modelID
                let parked = ParkedLoad()
                // Once the gate holder has registered its verified files, the
                // parked load of the same model is cancelled, woken and gone
                // before the holder reads any weight.
                let (loop, expectedHash) = try await registeredLoop(checkpoint, sandbox: sandbox) { _ in
                    guard let (loop, waiter) = parked.take() else { return }
                    waiter.cancel()
                    await loop.releaseLoadGateWaiters()
                    _ = await waiter.result
                }
                await loop.holdLoadGateForTest()
                let waiter = Task { try await loop.ensureModelLoaded(modelId: modelID) }
                var attempts = 0
                while await loop.loadGateWaiterCountForTest == 0, attempts < 500 {
                    attempts += 1
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(await loop.loadGateWaiterCountForTest == 1)
                parked.set(loop: loop, waiter: waiter)
                await loop.reopenLoadGateLeavingWaitersForTest()

                try await loop.ensureModelLoaded(modelId: modelID)
                await #expect(throws: CancellationError.self) { try await waiter.value }
                #expect(await loop.challengeModelHashes().perModel == [modelID: expectedHash])
                #expect(await loop.hasVerifiedWeightFilesForTesting(modelID))
                #expect(await loop.unloadModel(modelID))
            }
        }
    }
}

/// A load parked at the load gate, for the gate holder's hook to cancel.
private final class ParkedLoad: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (ProviderLoop, Task<Void, any Error>)?
    func set(loop: ProviderLoop, waiter: Task<Void, any Error>) { lock.withLock { pending = (loop, waiter) } }
    func take() -> (ProviderLoop, Task<Void, any Error>)? {
        lock.withLock {
            defer { pending = nil }
            return pending
        }
    }
}

/// A loop whose model is registered with its startup digest, as
/// `attachWeightHashes` registers it, and whose catalog serves the
/// checkpoint's manifest.
private func registeredLoop(
    _ checkpoint: TinyModelCheckpoint, sandbox: ModelLoadingSandbox,
    beforeModelLoad: (@Sendable (String) async -> Void)? = nil
) async throws -> (ProviderLoop, String) {
    var info = try checkpoint.scannedModelInfo()
    let snapshot = try checkpoint.resolvedSnapshot()
    let digest = try #require(WeightHasher.computeHash(snapshotDir: snapshot, modelID: checkpoint.modelID))
    info.weightHash = digest
    let loop = try await ModelLoadingFixtures.makeLoop(
        sandbox: sandbox, models: [info], modelHashes: [checkpoint.modelID: digest],
        beforeModelLoad: beforeModelLoad)
    try await ModelLoadingFixtures.publishCatalogManifests([checkpoint.modelID: snapshot], on: loop)
    return (loop, digest)
}

private final class WeightReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private struct TinyModelSlotFacts: Sendable {
    let modelType: String?
    let isVLM: Bool
    let tokenizer: TokenizerHandle
    let modelArtifactSHA256: String?
    let cacheEligibleWeightHash: String?
}

private extension ProviderLoop {
    func holdLoadGateForTest() { isLoadingAny = true }
    /// Opens the gate for the next load without waking the loads parked on it.
    func reopenLoadGateLeavingWaitersForTest() { isLoadingAny = false }
    var loadGateWaiterCountForTest: Int { loadGateWaiters.count }

    func tinyModelSlotFacts(_ modelId: String) -> TinyModelSlotFacts? {
        guard let slot = modelSlots[modelId] else { return nil }
        return TinyModelSlotFacts(
            modelType: slot.modelType, isVLM: slot.isVLM, tokenizer: slot.tokenizer,
            modelArtifactSHA256: slot.modelArtifactSHA256,
            cacheEligibleWeightHash: slot.cacheEligibleWeightHash)
    }
}
