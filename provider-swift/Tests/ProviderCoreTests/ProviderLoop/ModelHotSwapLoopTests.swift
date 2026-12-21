import Foundation
#if canImport(Darwin)
import Darwin
#endif
import Testing

@testable import ProviderCore

@Suite("Model hot-swap selection gate", .serialized)
struct ModelHotSwapLoopTests {
    private static let oldID = "test/hot-swap-old"

    private func setHotSwapEnv(_ value: String?) {
        ModelHotSwapSwitch.environmentKey.withCString { key in
            if let value {
                value.withCString { _ = setenv(key, $0, 1) }
            } else {
                _ = unsetenv(key)
            }
        }
    }

    private func makeLoop(sandbox: ModelLoadingSandbox) async throws
        -> (ProviderLoop, (bridge: EngineV2Bridge, engine: InertStubEngine))
    {
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox,
            models: [ModelLoadingFixtures.model(Self.oldID, memoryGb: 10, weightHash: "ho")],
            physicalBytes: 64 << 30,
            modelHashes: [Self.oldID: "ho"])
        await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1_000)
        let stub = makeInertStubBridge(modelId: Self.oldID)
        await loop.modelLoadingInstallSlot(Self.oldID, bridge: stub.bridge, weightsBytes: 10 << 30)
        await loop.beginServingDrain(owner: .modelSwitch)
        return (loop, stub)
    }

    @Test("switch off (=0) keeps the parent selection path byte for byte")
    func switchOffKeepsParentSelection() async throws {
        setHotSwapEnv("0")
        defer { setHotSwapEnv(nil) }
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let (loop, stub) = try await makeLoop(sandbox: sandbox)
        let oversize = ModelLoadingFixtures.model("test/oversize-target", memoryGb: 100, weightHash: "hb")

        try await loop.applyModelSelection(.init(models: [oversize], fingerprints: ["test/oversize-target": "fp"]))

        #expect(await loop.hotSwapTestAdvertisedModelIDs() == ["test/oversize-target"])
        #expect(await loop.modelLoadingResidentIDs().isEmpty)
        #expect(stub.engine.shutdownCalls == 1)
    }

    @Test("switch on refuses an oversize selection before unloading any resident")
    func switchOnRefusesOversizeBeforeUnload() async throws {
        setHotSwapEnv("1")
        defer { setHotSwapEnv(nil) }
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let (loop, stub) = try await makeLoop(sandbox: sandbox)
        let oversize = ModelLoadingFixtures.model("test/oversize-target", memoryGb: 100, weightHash: "hb")

        await #expect(throws: ModelSelectionFailure.self) {
            try await loop.applyModelSelection(.init(models: [oversize], fingerprints: ["test/oversize-target": "fp"]))
        }
        #expect(await loop.hotSwapTestAdvertisedModelIDs() == [Self.oldID])
        #expect(await loop.modelLoadingResidentIDs() == [Self.oldID])
        #expect(stub.engine.shutdownCalls == 0)
    }

    @Test("switch on keeps a same-hash resident and publishes the selection")
    func switchOnKeepsSameHashResident() async throws {
        setHotSwapEnv("1")
        defer { setHotSwapEnv(nil) }
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let (loop, stub) = try await makeLoop(sandbox: sandbox)
        let selected = ModelLoadingFixtures.model(Self.oldID, memoryGb: 10, weightHash: "ho")

        try await loop.applyModelSelection(.init(models: [selected], fingerprints: [Self.oldID: "fp"]))

        #expect(await loop.hotSwapTestAdvertisedModelIDs() == [Self.oldID])
        #expect(await loop.modelLoadingResidentIDs() == [Self.oldID])
        #expect(stub.engine.shutdownCalls == 0)
        #expect(await loop.modelLoadingFingerprint(Self.oldID) == "fp")
    }

    @Test("switch on restores every retired resident with eviction disabled when a retirement is superseded")
    func switchOnRestoresRetiredResidentsOnRetirementFailure() async throws {
        setHotSwapEnv("1")
        defer { setHotSwapEnv(nil) }
        let sandbox = try ModelLoadingSandbox()
        defer { sandbox.remove() }
        let oldA = "test/hot-swap-old-a"
        let oldB = "test/hot-swap-old-b"
        let loop = try await ModelLoadingFixtures.makeLoop(
            sandbox: sandbox,
            models: [
                ModelLoadingFixtures.model(oldA, memoryGb: 10, weightHash: "ha"),
                ModelLoadingFixtures.model(oldB, memoryGb: 20, weightHash: "hb"),
            ],
            physicalBytes: 64 << 30,
            modelHashes: [oldA: "ha", oldB: "hb"])
        await ModelLoadingFixtures.setAvailableMemory(loop, gb: 1_000)
        let shutdownA = makeInertStubBridge(modelId: oldA, onShutdown: {
            await loop.beginServingDrain(owner: .lifecycle)
        })
        let shutdownB = makeInertStubBridge(modelId: oldB)
        await loop.modelLoadingInstallSlot(oldA, bridge: shutdownA.bridge, weightsBytes: 10 << 30)
        await loop.modelLoadingInstallSlot(oldB, bridge: shutdownB.bridge, weightsBytes: 20 << 30)
        await loop.beginServingDrain(owner: .modelSwitch)
        let recorder = HotSwapRestoreRecorder()
        await loop.setHotSwapRestoreForTesting { modelID, allowEviction in
            await recorder.record(modelID: modelID, allowEviction: allowEviction)
            await loop.modelLoadingInstallSlot(modelID, bridge: makeInertStubBridge(modelId: modelID).bridge)
        }
        let replacement = ModelLoadingFixtures.model("test/hot-swap-new", memoryGb: 10, weightHash: "hn")

        await #expect(throws: ModelSelectionFailure.self) {
            try await loop.applyModelSelection(.init(
                models: [replacement], fingerprints: ["test/hot-swap-new": "fp"]))
        }

        #expect(await recorder.entries == [
            .init(modelID: oldB, allowEviction: false),
            .init(modelID: oldA, allowEviction: false),
        ])
        #expect(await loop.modelLoadingResidentIDs() == [oldA, oldB])
        #expect(await loop.hotSwapTestAdvertisedModelIDs() == [oldA, oldB])
        #expect(await loop.modelLoadingIsLoadingAny() == false)
        #expect(shutdownA.engine.shutdownCalls == 1)
        #expect(shutdownB.engine.shutdownCalls == 1)
    }
}

private actor HotSwapRestoreRecorder {
    struct Entry: Equatable, Sendable {
        let modelID: String
        let allowEviction: Bool
    }

    private(set) var entries: [Entry] = []

    func record(modelID: String, allowEviction: Bool) {
        entries.append(Entry(modelID: modelID, allowEviction: allowEviction))
    }
}

extension ProviderLoop {
    func hotSwapTestAdvertisedModelIDs() -> [String] {
        advertisedModels.keys.sorted()
    }
}
