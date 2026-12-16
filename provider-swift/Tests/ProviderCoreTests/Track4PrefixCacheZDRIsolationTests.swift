import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Track 4 ZDR isolation: a `memory_only` request never selects the shared
/// SSD/RAM prefix tiers, and only the RAM-only tier of its own slot may serve
/// it. Pure CPU-only checks; no MLX arrays or Metal fixtures are loaded.
@Suite("Track 4 prefix cache ZDR isolation")
struct Track4PrefixCacheZDRIsolationTests {
    private func probe(_ body: String) throws -> SealedPrefixCacheMetadata.BodyProbe {
        try JSONDecoder().decode(SealedPrefixCacheMetadata.BodyProbe.self, from: Data(body.utf8))
    }

    @Test("a sealed memory_only policy narrows the request without a nonce or scope")
    func memoryOnlyNarrowsWithoutReceiptBinding() throws {
        let sealed = try probe(#"{"model":"m","_darkbloom_cache":{"cache_policy":"memory_only"}}"#)
        #expect(sealed.cachePolicy == .memoryOnly)
        #expect(sealed.value == nil)
        // A malformed member still fails closed.
        #expect(try probe(#"{"_darkbloom_cache":null}"#).cachePolicy == .memoryOnly)
        #expect(try probe(#"{"_darkbloom_cache":"x"}"#).cachePolicy == .memoryOnly)
        #expect(try probe(#"{"_darkbloom_cache":{"cache_policy":1}}"#).cachePolicy == .memoryOnly)
        // Only the exact string "default" keeps the shared SSD tier.
        #expect(try probe(#"{"_darkbloom_cache":{"cache_policy":"default"}}"#).cachePolicy == .default)
        #expect(try probe(#"{"model":"m"}"#).cachePolicy == .default)
    }

    @Test("a memory_only request never selects the shared SSD tier with or without the RAM-only tier")
    func submissionPolicyNeverSelectsSSD() {
        for available in [false, true] {
            var policy = PrefixCacheSubmissionPolicy(
                cachePolicy: .memoryOnly, memoryOnlyTierAvailable: available)
            #expect(!policy.usesSSDTier)
            #expect(!policy.cacheEnabled(false))
            #expect(policy.usesMemoryOnlyTier == available)
            #expect(!policy.usesSSDTier)
            // Changing the tier availability later cannot widen access to SSD.
            policy.memoryOnlyTierAvailable = !available
            #expect(!policy.usesSSDTier)
        }
        let ordinary = PrefixCacheSubmissionPolicy(cachePolicy: .default, memoryOnlyTierAvailable: true)
        #expect(ordinary.usesSSDTier)
        #expect(!ordinary.usesMemoryOnlyTier)
    }

    @Test("another attempt's sealed scope is never applied to this attempt")
    func sealedScopeRequiresMatchingReceiptNonce() throws {
        let sealed = try probe(#"""
            {"_darkbloom_cache":{"nonce":"n-1","scope":"tenant-a","cache_policy":"memory_only",
             "repeated_prefix_tokens":2048}}
            """#)
        let metadata = try #require(sealed.value)
        #expect(sealed.cachePolicy == .memoryOnly)
        let frame = RemotePrefixCacheContext(cacheScope: "frame-scope", cacheReceiptNonce: "n-2")
        #expect(frame.applying(sealed: metadata) == frame)
        let matching = RemotePrefixCacheContext(cacheScope: "frame-scope", cacheReceiptNonce: "n-1")
        let applied = matching.applying(sealed: metadata)
        #expect(applied.scope == "tenant-a")
        #expect(applied.repeatedPrefixTokens == 2_048)
        // A present policy narrows even when the nonce belongs to another attempt.
        #expect(sealed.cachePolicy.permitsSSDTier == false)
    }

    @Test("memory_only receipts stay outside the ordinary receipt range")
    func memoryOnlyReceiptRange() {
        let marked = CBv2RequestID(7 | MemoryOnlyReceipt.bit)
        #expect(MemoryOnlyReceipt.contains(marked))
        #expect(!MemoryOnlyReceipt.contains(CBv2RequestID(7)))
        // A seeded engine tag bit is never a memory-only receipt.
        for seed: UInt64 in 0 ..< 8 {
            let seeded = EngineV2Bridge.stableSeededRawId(seed: seed, promptTokens: [1, 2, 3])
            #expect(!MemoryOnlyReceipt.contains(CBv2RequestID(seeded | MemoryOnlyReceipt.bit)))
        }
        #expect(!MemoryOnlyReceipt.contains(nil))
    }
}
