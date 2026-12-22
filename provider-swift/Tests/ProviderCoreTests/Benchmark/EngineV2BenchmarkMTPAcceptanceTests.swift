import Foundation
import MLXLMCommon
import ProviderCoreFoundation
import Testing
@_spi(Benchmarking) @testable import ProviderCore

@Suite("Production benchmark MTP acceptance", .serialized)
struct EngineV2BenchmarkMTPAcceptanceTests {
    @Test func publicSessionInstallsDefaultExactAndExplicitTypicalAcceptance() async throws {
        let modelID = "tiny/gemma-benchmark-acceptance"
        let fixture = try TinyGemmaMTPFixture.make(modelID: modelID)
        defer { fixture.remove() }
        let (targetDirectory, assistantDirectory) = (fixture.targetDirectory, fixture.assistantDirectory)
        let (container, tokenizer) = (fixture.container, fixture.tokenizer)
        let weightHash = try #require(WeightHasher.computeHash(snapshotDir: targetDirectory))
        let environment = ["DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_PREFIX_CACHE_MEMORY": "0",
                           EngineV2KVQuantizationPolicy.environmentKey: "native"]

        let defaultSession = try await EngineV2Factory.makeBenchmarkSession(
            modelId: modelID, modelDirectory: targetDirectory, isVLM: false,
            container: container, tokenizer: TokenizerHandle(tokenizer), verifiedWeightHash: weightHash,
            kvBytesCapacity: 64 << 20, mtpEnabled: true, assistantDirectory: assistantDirectory,
            kvBackendConfig: "contiguous", environment: environment)
        let defaultAcceptance = defaultSession.rawEngine.mtpMetricsSnapshot()?.acceptance
        let defaultCoupled = defaultSession.rawEngine.mtpEffectiveConfig?.coupledProposals
        await defaultSession.shutdown()
        #expect(defaultAcceptance == .exact)
        #expect(defaultCoupled == false)

        let typicalSession = try await EngineV2Factory.makeBenchmarkSession(
            modelId: modelID, modelDirectory: targetDirectory, isVLM: false,
            container: container, tokenizer: TokenizerHandle(tokenizer), verifiedWeightHash: weightHash,
            kvBytesCapacity: 64 << 20, mtpEnabled: true, mtpAcceptanceConfig: "typical",
            assistantDirectory: assistantDirectory, kvBackendConfig: "contiguous", environment: environment)
        let typicalAcceptance = typicalSession.rawEngine.mtpMetricsSnapshot()?.acceptance
        await typicalSession.shutdown()
        #expect(typicalAcceptance == .typical(delta: CBv2MTPAcceptance.defaultTypicalDelta))

        // DARKBLOOM_GEMMA4_MTP_COUPLED reaches the Gemma 4 engine's MTP config.
        let coupledSession = try await EngineV2Factory.makeBenchmarkSession(
            modelId: modelID, modelDirectory: targetDirectory, isVLM: false,
            container: container, tokenizer: TokenizerHandle(tokenizer), verifiedWeightHash: weightHash,
            kvBytesCapacity: 64 << 20, mtpEnabled: true, assistantDirectory: assistantDirectory,
            kvBackendConfig: "contiguous",
            environment: environment.merging([Gemma4MTPCoupledPolicy.coupledKey: " ON "]) { _, new in new })
        let coupled = coupledSession.rawEngine.mtpEffectiveConfig?.coupledProposals
        let coupledAcceptance = coupledSession.rawEngine.mtpMetricsSnapshot()?.acceptance
        await coupledSession.shutdown()
        #expect(coupled == true)
        #expect(coupledAcceptance == .exact)
    }
}
