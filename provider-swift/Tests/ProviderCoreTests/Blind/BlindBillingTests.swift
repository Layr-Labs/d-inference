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
