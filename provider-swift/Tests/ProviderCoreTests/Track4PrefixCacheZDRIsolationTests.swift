import Foundation
import MLX
@testable import MLXLMCommon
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
            #expect(policy.memoryOnly == !available)
            #expect(!policy.usesSSDTier)
            // Changing the tier availability later cannot widen access to SSD.
            policy.memoryOnlyTierAvailable = !available
            #expect(!policy.usesSSDTier)
        }
        let ordinary = PrefixCacheSubmissionPolicy(cachePolicy: .default, memoryOnlyTierAvailable: true)
        #expect(ordinary.usesSSDTier)
        #expect(!ordinary.usesMemoryOnlyTier)
        #expect(!ordinary.memoryOnly)
    }

    @Test("the sealed memory_only policy reaches CBv2Request.memoryOnly where the SDK may close every cache path")
    func translationCarriesMemoryOnly() {
        let request = ChatCompletionRequest(
            model: "m",
            messages: [ChatMessage(role: "user", content: "hello")])
        for available in [false, true] {
            let policy = PrefixCacheSubmissionPolicy(
                cachePolicy: .memoryOnly, memoryOnlyTierAvailable: available)
            let cbv2 = EngineV2Translation.cbv2Request(
                id: CBv2RequestID(11),
                promptTokens: [1, 2, 3],
                request: request,
                defaultMaxTokens: 8,
                stopTokenIds: [],
                cacheScope: "tenant-a",
                cacheEnabled: policy.cacheEnabled(true),
                memoryOnly: policy.memoryOnly)
            #expect(cbv2.memoryOnly == !available)
            #expect(cbv2.allowsSharedPrefixCache == available)
            #expect(cbv2.prefixCacheEnabled == available)
        }
        let ordinary = PrefixCacheSubmissionPolicy(cachePolicy: .default, memoryOnlyTierAvailable: true)
        let cbv2Ordinary = EngineV2Translation.cbv2Request(
            id: CBv2RequestID(12),
            promptTokens: [1, 2, 3],
            request: request,
            defaultMaxTokens: 8,
            stopTokenIds: [],
            cacheScope: "tenant-a",
            cacheEnabled: ordinary.cacheEnabled(true),
            memoryOnly: ordinary.memoryOnly)
        #expect(!cbv2Ordinary.memoryOnly)
        #expect(cbv2Ordinary.allowsSharedPrefixCache)
    }

    @Test("memory_only RAM tier refuses out-of-band donations and media-identity manifests")
    func memoryOnlyTierRefusesOutOfBandDonation() async throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let pool = MemoryOnlyCheckpointTierTests.pool()
        let tier = MemoryOnlyCheckpointTierTests.tier(fixture, pool: pool)
        defer { tier.close() }

        // A request with cluster media (no multimodal input, no manifest media
        // identity) is refused at stage and remembered so its donation cannot
        // enter the RAM-only pool under a text key.
        let receipt = MemoryOnlyCheckpointTierTests.marked(1)
        var request = fixture.request(scope: "tenant-a")
        request.clusterStillImages = Data([1, 2, 3])
        let result = await tier.stage(
            requestID: receipt, request: request,
            reserveReadScratch: { throw CancellationError() },
            makeImportPlan: { _ in throw CancellationError() })
        #expect(result.disposition == .skippedPolicy)
        let source = try fixture.source(position: 256, scope: "tenant-a")
        let positions = await withCheckedContinuation { continuation in
            tier.donate(source, requestID: receipt, tokens: fixture.tokens, cacheSalt: "tenant-a") {
                continuation.resume(returning: $0)
            }
        }
        #expect(positions.isEmpty)
        #expect(pool.snapshot.entries == 0 && pool.bytesInUse == 0)
        #expect(pool.snapshot.stores[.refusedPolicy] == 1)

        // A manifest carrying a hybrid media identity is refused independently.
        let mediaReceipt = MemoryOnlyCheckpointTierTests.marked(2)
        let identity = try CBv2HybridPrefixIdentity(digest: Data(repeating: 0x5a, count: 32))
        let manifest = try CBv2CompleteCheckpointManifest(
            identity: fixture.identity, position: 256, chunkSize: 256,
            prefixTokens: Array(fixture.tokens.prefix(256)), cacheSalt: "tenant-a",
            assistantCodecID: nil, tensors: try fixture.codec.tensorDescriptors(position: 256),
            backendLayout: fixture.backendLayout, mediaIdentity: identity)
        let arrays = manifest.tensors.enumerated().map { index, tensor in
            MLXArray(Array(repeating: Float(index + 1), count: tensor.byteCount / 4)).reshaped(tensor.shape)
        }
        eval(arrays)
        let mediaSource = CBv2CompleteCheckpointExport(
            manifest: manifest, arrays: arrays, usesProcessMemoryOwner: fixture.sharedPaged)
        let mediaPositions = await withCheckedContinuation { continuation in
            tier.donate(mediaSource, requestID: mediaReceipt, tokens: fixture.tokens,
                cacheSalt: "tenant-a") { continuation.resume(returning: $0) }
        }
        #expect(mediaPositions.isEmpty)
        #expect(pool.snapshot.entries == 0 && pool.snapshot.stores[.refusedPolicy] == 2)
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
