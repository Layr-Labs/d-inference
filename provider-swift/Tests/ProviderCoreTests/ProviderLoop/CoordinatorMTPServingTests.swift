import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

private let servedGemmaID = "gemma-4-26b-qat-4bit"
private let servedGemma = ModelInfo(id: servedGemmaID, modelType: "gemma4", sizeBytes: 1, estimatedMemoryGb: 1)

/// A coordinator-serving loop whose owner configured a local drafter and
/// typical acceptance, globally and for one model.
private func loopWithLocalOnlyMTPSettings(drafterPath: String) throws -> ProviderLoop {
    try ProviderLoop(
        config: ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: HardwareInfo(
                machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                memoryGb: 64, memoryAvailableGb: 60,
                cpuCores: .init(total: 16, performance: 12, efficiency: 4),
                gpuCores: 40, memoryBandwidthGbs: 546),
            models: [servedGemma],
            config: ProviderConfig(
                provider: .init(name: "mtp-serving", memoryReserveGB: 0),
                backend: .init(
                    idleTimeoutMins: 0, maxModelSlots: 2, mtpMode: .on, mtpDrafterPath: drafterPath,
                    mtpAcceptance: "typical", mtpAcceptanceByModel: [servedGemmaID: "typical"]),
                coordinator: .init(heartbeatIntervalSecs: 60))),
        attestationSigner: nil)
}

@Suite("Coordinator serving reads only catalog drafters and exact acceptance")
struct CoordinatorMTPServingTests {
    @Test("a local drafter path is not loaded; the loop drafts with the verified catalog assistant")
    func localDrafterIsIgnored() async throws {
        let local = try mtpFloorArtifact()
        defer { try? FileManager.default.removeItem(at: local.directory) }

        // The local server honours the same path.
        let server = StandaloneServer(config: .init(mtpMode: .on, mtpDrafterPath: local.directory.path),
            models: [servedGemma])
        let standalone = await server.specDecPreparation(modelId: servedGemmaID, modelInfo: servedGemma)
        #expect(standalone.artifact?.source == .local)
        await server.stop()

        let loop = try loopWithLocalOnlyMTPSettings(drafterPath: local.directory.path)
        let withoutCatalog = await loop.specDecPreparation(
            modelId: servedGemmaID, modelInfo: servedGemma, allowDownload: false, logStatus: false)
        #expect(withoutCatalog.artifact == nil)
        #expect(withoutCatalog.status.reason == .artifactNotCached)

        let catalog = try CatalogAssistantFixture.publish(modelID: servedGemmaID)
        defer { catalog.remove() }
        await loop.setSpecDecFunnelForTesting(catalog.funnel)
        let prepared = await loop.specDecPreparation(
            modelId: servedGemmaID, modelInfo: servedGemma, allowDownload: false, logStatus: false)
        let artifact = try #require(prepared.artifact)
        #expect(artifact.source == .catalog)
        #expect(artifact.directory == catalog.directory)
        await catalog.funnel.shutdown()
    }

    @Test("a slot the loop builds accepts drafts exactly though typical acceptance is configured")
    func builtSlotAcceptsExactly() async throws {
        let modelID = "tiny/gemma-serving-acceptance"
        let fixture = try TinyGemmaMTPFixture.make(modelID: modelID)
        defer { fixture.remove() }
        let loop = try loopWithLocalOnlyMTPSettings(drafterPath: fixture.assistantDirectory.path)
        // The assistant is handed to the build directly: this checks the acceptance rule the loop installs.
        let assistant = try #require(SpecDecStore.inspectLocalArtifact(path: fixture.assistantDirectory.path))
        let bundle = try await loop.makeEngineV2BundleForSlot(
            modelId: modelID, modelType: "gemma4_text", modelDirectory: fixture.targetDirectory,
            container: fixture.container, tokenizer: TokenizerHandle(fixture.tokenizer),
            sizing: SlotSizingSnapshot(weightsBytes: 1 << 20, fp16KVBytesPerToken: 1_024,
                                       maxContextLength: 4_096, defaultMaxTokens: 256),
            kvBytesCapacity: 64 << 20,
            specDecPreparation: SpecDecPreparation(artifact: assistant, status: .candidate(assistant)),
            preparedModel: nil, registerInRuntime: false)
        let engine = await bundle.bridge.ownedEngine as? EngineV2
        let acceptance = engine?.mtpMetricsSnapshot()?.acceptance
        await bundle.bridge.shutdown()
        bundle.releaseAssistant()
        #expect(bundle.mtpStatus.active)
        #expect(acceptance == .exact)
    }

    @Test("typical acceptance is not read: every served model accepts exactly; the config is untouched")
    func typicalAcceptanceIsIgnored() async throws {
        let loop = try loopWithLocalOnlyMTPSettings(drafterPath: "/nonexistent/drafter")
        let served = await loop.mtpServingBackend
        #expect(served.mtpDrafterPath == nil)
        for id in [servedGemmaID, "EigenLabs/Qwen3.8-27B-4bit-mtp"] {
            let resolution = MTPAcceptancePolicy.resolve(
                global: served.mtpAcceptance, byModel: served.mtpAcceptanceByModel, modelID: id)
            #expect(resolution.acceptance == .exact)
        }
        // Only the loop's reading changes: the owner's settings stay for the local server and the saved config.
        let configured = await loop.loopConfig.config.backend
        #expect(configured.mtpAcceptance == "typical")
        #expect(configured.mtpAcceptanceByModel == [servedGemmaID: "typical"])
        #expect(configured.mtpDrafterPath == "/nonexistent/drafter")
        #expect(served.mtpMode == configured.mtpMode)
    }
}
