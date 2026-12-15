import Foundation
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

// The provider loop loads a tiny synthetic model through the real loader:
// path lookup in the model cache, weight hash, config and weights, tokenizer,
// sizing, the real CBv2 engine and slot install. The load-admission budget is
// scripted (ScriptedProviderMemory). The two measured headroom checks after
// the load read the real machine; the tiny model leaves that headroom as it
// was.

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

        @Test("A cold load and a reload each read and verify the full weights")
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
                await loop.setLoadWeightHasherForTesting { directory, id in
                    reads.increment()
                    return WeightHasher.computeHash(snapshotDir: directory, modelID: id)
                }

                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(reads.value == 2)
                let firstBridge = try #require(await loop.slotBridgeForTesting(modelId: modelID))
                #expect(await loop.unloadModel(modelID))

                // Unchanged files: the reload reads every byte again, before and
                // after its load, and installs a new engine with the same digest.
                try await loop.ensureModelLoaded(modelId: modelID)
                #expect(reads.value == 4)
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

                // Same name, size and modification time (pinned to a whole
                // second, which the file system restores exactly); one byte differs.
                let weights = try checkpoint.resolvedSnapshot().appendingPathComponent("model.safetensors")
                let original = try Data(contentsOf: weights)
                let modified = Date(timeIntervalSince1970: 1_700_000_000)
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: weights.path)
                let attributes = try FileManager.default.attributesOfItem(atPath: weights.path)
                var edited = original
                edited[edited.count - 1] ^= 0x01
                try edited.write(to: weights)
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: weights.path)
                let after = try FileManager.default.attributesOfItem(atPath: weights.path)
                #expect(after[.size] as? UInt64 == attributes[.size] as? UInt64)
                #expect(after[.modificationDate] as? Date == modified)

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
    }
}

/// A loop whose model is registered with its startup digest, as
/// `attachWeightHashes` registers it, and that fetches no catalog.
private func registeredLoop(
    _ checkpoint: TinyModelCheckpoint, sandbox: ModelLoadingSandbox
) async throws -> (ProviderLoop, String) {
    var info = try checkpoint.scannedModelInfo()
    let digest = try #require(WeightHasher.computeHash(
        snapshotDir: try checkpoint.resolvedSnapshot(), modelID: checkpoint.modelID))
    info.weightHash = digest
    let loop = try await ModelLoadingFixtures.makeLoop(
        sandbox: sandbox, models: [info], modelHashes: [checkpoint.modelID: digest])
    await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: nil))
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
    func tinyModelSlotFacts(_ modelId: String) -> TinyModelSlotFacts? {
        guard let slot = modelSlots[modelId] else { return nil }
        return TinyModelSlotFacts(
            modelType: slot.modelType, isVLM: slot.isVLM, tokenizer: slot.tokenizer,
            modelArtifactSHA256: slot.modelArtifactSHA256,
            cacheEligibleWeightHash: slot.cacheEligibleWeightHash)
    }
}
