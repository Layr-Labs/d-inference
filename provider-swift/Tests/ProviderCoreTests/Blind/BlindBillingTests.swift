import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Blind billing measurements")
struct BlindBillingTests {
    @Test("only measured totals for the delivered row are billable")
    func measuredUsage() async {
        let bounds = BlindRequestBounds(.init(maxTokens: 8, promptTokenBound: 24, cacheSalt: nil))
        #expect(bounds.admit(promptTokens: 12))
        #expect(!bounds.canSignUsage(prompt: 12, completion: 2, hasReasoning: false, cached: 0, engineCached: 0))
        await BlindRequestBounds.$current.withValue(bounds) {
            await Task {
                BlindRequestBounds.current?.recordTerminal(prompt: 12, completion: 2)
            }.value
        }
        #expect(bounds.canSignUsage(prompt: 12, completion: 2, hasReasoning: false, cached: 3, engineCached: 3))
        #expect(!bounds.canSignUsage(prompt: 12, completion: 2, hasReasoning: true, cached: 3, engineCached: 3))
        #expect(!bounds.canSignUsage(prompt: 12, completion: 2, hasReasoning: false, cached: 0, engineCached: nil))
        #expect(!bounds.canSignUsage(prompt: 12, completion: 2, hasReasoning: false, cached: 0, engineCached: 3))
        #expect(bounds.admit(promptTokens: 14))
        #expect(!bounds.canSignUsage(prompt: 12, completion: 2, hasReasoning: false, cached: 3, engineCached: 3))
    }

    @Test("resident memory cache hits align block-rounded anchor counts with the engine signal")
    func residentCacheBlockRoundingParity() throws {
        let evidence = try #require(ResidentPrefixCacheEvidence(
            modelId: "model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractID: String(repeating: "b", count: 64)))
        let proof = try #require(evidence.promptProof(tokens: Array(repeating: 7, count: 513), scope: "tenant"))

        for (rawMatched, expectedResolved) in [(300, 256), (128, 0)] {
            let signal = EngineV2RequestUsageSignal()
            signal.recordResidentPrompt(proof)
            #expect(signal.resolvedPrefixCacheHitTokens == nil)
            signal.record(usage: CBv2Usage(
                promptTokens: 513,
                completionTokens: 2,
                prefixCacheOutcome: .hit,
                prefixCacheTier: .resident,
                prefixCacheMatchedTokens: rawMatched,
                prefixCachePrefillTokensSaved: rawMatched))
            #expect(signal.prefixCacheHitTokens == rawMatched)
            #expect(signal.lookupResult?.cachedTokens == expectedResolved)
            #expect(signal.resolvedPrefixCacheHitTokens == expectedResolved)

            let bounds = BlindRequestBounds(.init(maxTokens: 8, promptTokenBound: 1024, cacheSalt: nil))
            #expect(bounds.admit(promptTokens: 513))
            bounds.recordTerminal(prompt: 513, completion: 2)
            #expect(bounds.canSignUsage(
                prompt: 513, completion: 2, hasReasoning: false,
                cached: signal.lookupResult?.cachedTokens ?? 0,
                engineCached: signal.resolvedPrefixCacheHitTokens))
        }

        // Cache-disabled with a spurious engine hit still fails closed.
        let disabled = EngineV2RequestUsageSignal()
        disabled.recordCacheDisabled(tier: .memory)
        disabled.record(usage: CBv2Usage(
            promptTokens: 513, completionTokens: 2,
            prefixCacheOutcome: .hit, prefixCacheTier: .resident,
            prefixCacheMatchedTokens: 256, prefixCachePrefillTokensSaved: 256))
        let bounds = BlindRequestBounds(.init(maxTokens: 8, promptTokenBound: 1024, cacheSalt: nil))
        #expect(bounds.admit(promptTokens: 513))
        bounds.recordTerminal(prompt: 513, completion: 2)
        #expect(!bounds.canSignUsage(
            prompt: 513, completion: 2, hasReasoning: false,
            cached: disabled.lookupResult?.cachedTokens ?? 0,
            engineCached: disabled.resolvedPrefixCacheHitTokens))
    }

    @Test("blind v1 reasoning admission refuses reasoning models, active parsers, and Super with thinking enabled")
    func reasoningAdmission() {
        let plainBody = Data(#"{"model":"m","messages":[{"role":"user","content":"hi"}]}"#.utf8)
        let superThinkingOff = Data(
            #"{"model":"m","messages":[{"role":"user","content":"hi"}],"chat_template_kwargs":{"enable_thinking":false}}"#.utf8
        )
        #expect(!ProviderLoop.blindReasoningUnsupported(
            modelID: "non-reasoning", modelType: nil, superOwner: false,
            reasoningParser: ReasoningParserFormat.none, decryptedBody: plainBody))
        #expect(ProviderLoop.blindReasoningUnsupported(
            modelID: "non-reasoning", modelType: nil, superOwner: false,
            reasoningParser: nil, decryptedBody: plainBody))
        #expect(ProviderLoop.blindReasoningUnsupported(
            modelID: "non-reasoning", modelType: nil, superOwner: false,
            reasoningParser: .qwen3, decryptedBody: plainBody))
        #expect(ProviderLoop.blindReasoningUnsupported(
            modelID: "qwen", modelType: "qwen3_5", superOwner: false,
            reasoningParser: ReasoningParserFormat.none, decryptedBody: plainBody))
        #expect(ProviderLoop.blindReasoningUnsupported(
            modelID: "super", modelType: "nemotron_h_omni", superOwner: true,
            reasoningParser: nil, decryptedBody: plainBody))
        #expect(!ProviderLoop.blindReasoningUnsupported(
            modelID: "super", modelType: "nemotron_h_omni", superOwner: true,
            reasoningParser: nil, decryptedBody: superThinkingOff))
    }

    @Test("ordinary cancellation floors remain available when engine counts are missing")
    func ordinaryUsageFloors() throws {
        let partial = StreamedGenerationUsage(promptTokens: 0, completionTokens: 0,
            contentFrameCount: 2, deliveredCompletionTokenFloor: 3, hasVisibleOutput: true)
        let usage = try #require(partial.cancelledUsageInfo(promptTokenFloor: 12))
        #expect(usage.promptTokens == 12)
        #expect(usage.completionTokens == 3)
        let bounds = BlindRequestBounds(.init(maxTokens: 8, promptTokenBound: 24, cacheSalt: nil))
        #expect(bounds.admit(promptTokens: 12))
        bounds.recordTerminal(prompt: 0, completion: 0)
        #expect(!bounds.canSignUsage(prompt: 12, completion: 3, hasReasoning: false, cached: 0, engineCached: 0))
    }
}
