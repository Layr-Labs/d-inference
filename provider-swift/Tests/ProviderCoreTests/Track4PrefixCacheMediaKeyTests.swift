import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

/// Track 4 multimodal pre-media prefix keys and the provider-internal media
/// content descriptor proposal (not a cross-repo agreed format). Default OFF
/// keeps the parent media-bound key path unchanged; ON derives pre-media text
/// keys byte-identical to the v1 block chain and a tenant-independent content
/// key, while ZDR (`memory_only`) never uses the shared key space.
@Suite("Track 4 prefix cache multimodal pre-media keys")
struct Track4PrefixCacheMediaKeyTests {
    private let contract = String(repeating: "b", count: 64)
    private let mediaBoundScope = "media-bound-scope"
    private let enabled = [EngineV2MediaPrefixCacheKeys.environmentKey: "1"]

    private func embedding(_ values: [Float], spanLength: Int) -> MLXArray {
        MLXArray(values).reshaped([1, spanLength, values.count / spanLength])
    }

    private func positions(length: Int, tailOffset: Int32 = 0) -> CBv2PositionState {
        let values: [Int32] = (0 ..< 3).flatMap { _ in
            (0 ..< length).map { index in
                let value = Int32(index)
                return index >= 8 ? value + tailOffset : value
            }
        }
        return CBv2PositionState(
            promptPositionIds: MLXArray(values).reshaped([3, 1, length]),
            decodeDeltas: [7])
    }

    private func tokens(_ count: Int) -> [Int] {
        (0 ..< count).map { $0 + 11 }
    }

    private func makePlan(
        embeddings: [MLXArray]? = nil,
        kinds: [EngineV2VisionPrefill.SpanKind] = [.image],
        spans: [CBv2ImageSpan] = [CBv2ImageSpan(tokenOffset: 8, length: 2)],
        deepstack: [[MLXArray]] = [],
        attention: CBv2MultimodalAttention = .causal,
        positionState: CBv2PositionState? = nil,
        useDefaultPositions: Bool = true,
        cacheSalt: String? = "tenant-a",
        blockSize: Int = 4
    ) throws -> MediaPrefixBlockKeyPlan {
        try #require(try EngineV2MediaPrefixCacheKeys.plan(
            spans: spans, spanKinds: kinds,
            embeddings: embeddings ?? [embedding([1, 2, 3, 4], spanLength: 2)],
            deepstackEmbeddings: deepstack, attention: attention,
            positionState: positionState ?? (useDefaultPositions ? positions(length: 12) : nil),
            cacheSalt: cacheSalt, promptContractID: contract,
            blockSize: blockSize,
            environment: enabled))
    }

    @Test("the switch is default off and plan returns nil before touching any array")
    func switchOffReturnsNil() throws {
        let key = EngineV2MediaPrefixCacheKeys.environmentKey
        #expect(key == "DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS")
        #expect(EngineV2MediaPrefixCacheKeys.mediaBlockChainVersion == "darkbloom-block-chain-v2-media")
        #expect(!EngineV2MediaPrefixCacheKeys.isEnabled(environment: [:]))
        for value in ["", " ", "0", "false", "no", "off", "maybe"] {
            #expect(!EngineV2MediaPrefixCacheKeys.isEnabled(environment: [key: value]), "\(value)")
        }
        for value in ["1", "true", "TRUE", " yes ", "On"] {
            #expect(EngineV2MediaPrefixCacheKeys.isEnabled(environment: [key: value]), "\(value)")
        }
        // Off: invalid/empty geometry is not even inspected.
        let off = try EngineV2MediaPrefixCacheKeys.plan(
            spans: [], spanKinds: [], embeddings: [], deepstackEmbeddings: [],
            attention: .causal, positionState: nil, cacheSalt: "tenant-a",
            promptContractID: contract, blockSize: 4, environment: [:])
        #expect(off == nil)
        #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry) {
            try EngineV2MediaPrefixCacheKeys.plan(
                spans: [], spanKinds: [], embeddings: [], deepstackEmbeddings: [],
                attention: .causal, positionState: nil, cacheSalt: "tenant-a",
                promptContractID: contract, blockSize: 4,
                environment: [key: "1"])
        }
    }

    @Test("pre-media blocks match the v1 block chain and stay identical across different media content")
    func preMediaKeysMatchV1AndIgnoreMedia() throws {
        let planA = try makePlan(embeddings: [embedding([1, 2, 3, 4], spanLength: 2)])
        let planB = try makePlan(embeddings: [embedding([9, 8, 7, 6], spanLength: 2)])
        #expect(planA.blockSize == 4)
        #expect(planA.firstMediaTokenOffset == 8)
        #expect(planA.prefixBlockCount == 2)
        #expect(planA.prefixTokenCount == 8)
        #expect(planA.prefixScope == "tenant-a")
        #expect(planA.attentionContract == 1)
        #expect(planA.preMediaPositionDigest != nil)
        #expect(planA.prefixScope == planB.prefixScope)

        let prompt = tokens(10)
        let hashesA = planA.prefixChainHashes(tokens: prompt, promptContractID: contract)
        let hashesB = planB.prefixChainHashes(tokens: prompt, promptContractID: contract)
        #expect(hashesA.count == 2)
        #expect(hashesA == hashesB)
        #expect(hashesA.allSatisfy { $0.count == 32 })
        // Byte-identical to the parent v1 hasher with the tenant scope verbatim.
        let v1 = CBv2BlockHasher(blockSize: 4, promptContractID: contract, scopeID: "tenant-a")
        #expect(hashesA == v1.chainHashes(tokens: prompt, maxBlocks: 2))

        // Media content still partitions the per-chunk digests and is deterministic.
        #expect(planA.mediaChunkDigests.count == 1)
        #expect(planA.mediaChunkDigests != planB.mediaChunkDigests)
        #expect(planA.mediaChunkDigests.allSatisfy { $0.count == 32 })
        #expect(planA.mediaChunkDigests == (try makePlan()).mediaChunkDigests)
    }

    @Test("the block containing the first media token and later blocks keep the media-bound scope")
    func blockBoundaryScope() throws {
        let plan = try makePlan()
        #expect(plan.scope(blockIndex: 0, mediaBoundScope: mediaBoundScope) == plan.prefixScope)
        #expect(plan.scope(blockIndex: 1, mediaBoundScope: mediaBoundScope) == plan.prefixScope)
        #expect(plan.scope(blockIndex: 2, mediaBoundScope: mediaBoundScope) == mediaBoundScope)
        #expect(plan.scope(blockIndex: 5, mediaBoundScope: mediaBoundScope) == mediaBoundScope)

        let prompt = tokens(12)
        let prefixBlock = Array(prompt[4 ..< 8])[...]
        let mediaBlock = Array(prompt[8 ..< 12])[...]
        let prefixHasher = CBv2BlockHasher(blockSize: 4, promptContractID: contract, scopeID: plan.prefixScope)
        let mediaHasher = CBv2BlockHasher(blockSize: 4, promptContractID: contract, scopeID: mediaBoundScope)
        let parent = Data(repeating: 0x42, count: 32)
        #expect(plan.blockHash(parent: parent, blockTokens: prefixBlock, blockIndex: 1,
            mediaBoundScope: mediaBoundScope, promptContractID: contract)
            == prefixHasher.blockHash(parent: parent, blockTokens: prefixBlock, blockIndex: 1))
        #expect(plan.blockHash(parent: parent, blockTokens: mediaBlock, blockIndex: 2,
            mediaBoundScope: mediaBoundScope, promptContractID: contract)
            == mediaHasher.blockHash(parent: parent, blockTokens: mediaBlock, blockIndex: 2))
        #expect(plan.blockHash(parent: parent, blockTokens: mediaBlock, blockIndex: 2,
            mediaBoundScope: mediaBoundScope, promptContractID: contract)
            != prefixHasher.blockHash(parent: parent, blockTokens: mediaBlock, blockIndex: 2))
        #expect(plan.blockHash(parent: parent, blockTokens: prefixBlock, blockIndex: 1,
            mediaBoundScope: mediaBoundScope, promptContractID: contract)
            != mediaHasher.blockHash(parent: parent, blockTokens: prefixBlock, blockIndex: 1))
    }

    @Test("integer floor division excludes a partial pre-media block and short prompts yield no hashes")
    func floorDivisionAndShortPrompt() throws {
        // Media at offset 10: blocks 0..1 (tokens 0..7) are wholly pre-media;
        // block 2 (tokens 8..11) contains the first media token.
        let partial = try makePlan(
            embeddings: [embedding([1, 2, 3, 4], spanLength: 2)],
            spans: [CBv2ImageSpan(tokenOffset: 10, length: 2)])
        #expect(partial.firstMediaTokenOffset == 10)
        #expect(partial.prefixBlockCount == 2)
        #expect(partial.prefixTokenCount == 8)
        #expect(partial.prefixChainHashes(tokens: tokens(7), promptContractID: contract).isEmpty)
        #expect(partial.prefixChainHashes(tokens: tokens(8), promptContractID: contract).count == 2)

        // Media inside block 0: no whole pre-media block exists, so no plan.
        let firstBlock = try EngineV2MediaPrefixCacheKeys.plan(
            spans: [CBv2ImageSpan(tokenOffset: 2, length: 1)], spanKinds: [.image],
            embeddings: [embedding([1, 2], spanLength: 1)], deepstackEmbeddings: [],
            attention: .causal, positionState: positions(length: 12),
            cacheSalt: "tenant-a", promptContractID: contract, blockSize: 4,
            environment: [EngineV2MediaPrefixCacheKeys.environmentKey: "on"])
        #expect(firstBlock == nil)
    }

    @Test("tenant scope, block size, attention contract and pre-media positions stay explicit")
    func scopeInputs() throws {
        let baseline = try makePlan()
        let prompt = tokens(10)
        let baselineHash = baseline.prefixChainHashes(tokens: prompt, promptContractID: contract)

        let otherTenant = try makePlan(cacheSalt: "tenant-b")
        #expect(otherTenant.prefixScope == "tenant-b")
        #expect(otherTenant.prefixChainHashes(tokens: prompt, promptContractID: contract) != baselineHash)

        // Nil or empty tenant salt fails closed instead of entering an
        // unscoped shared namespace, even when the SDK require-salt flag is off.
        for salt in [nil, ""] as [String?] {
            #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt) {
                try EngineV2MediaPrefixCacheKeys.plan(
                    spans: [CBv2ImageSpan(tokenOffset: 8, length: 2)], spanKinds: [.image],
                    embeddings: [embedding([1, 2, 3, 4], spanLength: 2)], deepstackEmbeddings: [],
                    attention: .causal, positionState: positions(length: 12),
                    cacheSalt: salt, promptContractID: contract, blockSize: 4,
                    environment: enabled)
            }
        }

        let otherContract = try makePlan()
        #expect(otherContract.prefixChainHashes(tokens: prompt, promptContractID: String(repeating: "d", count: 64))
            != baselineHash)

        let bidirectional = try makePlan(attention: .bidirectionalSpans)
        #expect(bidirectional.attentionContract == 2)
        #expect(bidirectional.prefixScope == baseline.prefixScope)

        let smallerBlocks = try makePlan(blockSize: 2)
        #expect(smallerBlocks.prefixBlockCount == 4)
        #expect(smallerBlocks.prefixTokenCount == 8)
        #expect(smallerBlocks.prefixChainHashes(tokens: prompt, promptContractID: contract)
            != baselineHash)

        // Without out-of-band positions the plan is still valid with no position digest.
        let noPositions = try makePlan(useDefaultPositions: false)
        #expect(noPositions.preMediaPositionDigest == nil)
        #expect(noPositions.prefixChainHashes(tokens: prompt, promptContractID: contract) == baselineHash)

        // Pre-media positions are part of the position digest; media-tail positions are not.
        let changedTail = try makePlan(positionState: positions(length: 12, tailOffset: 5))
        #expect(changedTail.preMediaPositionDigest == baseline.preMediaPositionDigest)
        #expect(changedTail.prefixChainHashes(tokens: prompt, promptContractID: contract) == baselineHash)

        var changedPrefixValues = positions(length: 12).promptPositionIds.asArray(Int32.self)
        changedPrefixValues[3] += 1
        let changedPrefix = try makePlan(positionState: CBv2PositionState(
            promptPositionIds: MLXArray(changedPrefixValues).reshaped([3, 1, 12]), decodeDeltas: [7]))
        #expect(changedPrefix.preMediaPositionDigest != baseline.preMediaPositionDigest)
        // The position slice is metadata for the v2 chain; v1 pre-media hashes are token-only.
        #expect(changedPrefix.prefixChainHashes(tokens: prompt, promptContractID: contract) == baselineHash)
    }

    @Test("provider-internal media content key is default off and hashes the documented binary framing")
    func mediaContentKey() throws {
        #expect(EngineV2MediaContentKey.domain == "darkbloom.media-content.v1")
        let descriptor = EngineV2MediaContentKey.Descriptor(
            kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 1,
            samplerConfig: "bilinear", canonicalUprightRGB8: Data((0 ..< 18).map { UInt8($0) }))
        #expect(EngineV2MediaContentKey.key(descriptor, environment: [:]) == nil)
        #expect(EngineV2MediaContentKey.key(descriptor, environment: [
            EngineV2MediaPrefixCacheKeys.environmentKey: "0",
        ]) == nil)
        let key = try #require(EngineV2MediaContentKey.key(descriptor, environment: enabled))
        #expect(key.count == 32)
        #expect(EngineV2MediaContentKey.key(descriptor, environment: enabled) == key)

        // Independent oracle for the provider-internal proposal framing:
        // domain || u32be(len(kind)) || kind || u32be(w) || u32be(h) || u32be(frames)
        // || u32be(len(sampler)) || sampler || SHA256(raster)
        var input = Data("darkbloom.media-content.v1".utf8)
        func appendUInt32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { input.append(contentsOf: $0) } }
        appendUInt32(5); input.append(Data("image".utf8))
        appendUInt32(2); appendUInt32(3); appendUInt32(1)
        appendUInt32(8); input.append(Data("bilinear".utf8))
        input.append(Data(SHA256.hash(data: descriptor.canonicalUprightRGB8)))
        #expect(Data(SHA256.hash(data: input)) == key)

        func raster(width: Int, height: Int, frames: Int = 1, seed: UInt8 = 1) -> Data {
            Data((0 ..< (width * height * frames * 3)).map { UInt8(truncatingIfNeeded: $0 &+ Int(seed)) })
        }
        let variants: [EngineV2MediaContentKey.Descriptor] = [
            .init(kind: "video", uprightWidth: 2, uprightHeight: 3, frames: 1,
                  samplerConfig: "bilinear", canonicalUprightRGB8: raster(width: 2, height: 3)),
            .init(kind: "image", uprightWidth: 4, uprightHeight: 3, frames: 1,
                  samplerConfig: "bilinear", canonicalUprightRGB8: raster(width: 4, height: 3)),
            .init(kind: "image", uprightWidth: 2, uprightHeight: 9, frames: 1,
                  samplerConfig: "bilinear", canonicalUprightRGB8: raster(width: 2, height: 9)),
            .init(kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 2,
                  samplerConfig: "bilinear", canonicalUprightRGB8: raster(width: 2, height: 3, frames: 2)),
            .init(kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 1,
                  samplerConfig: "nearest", canonicalUprightRGB8: raster(width: 2, height: 3)),
            .init(kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 1,
                  samplerConfig: "bilinear", canonicalUprightRGB8: raster(width: 2, height: 3, seed: 2)),
        ]
        for variant in variants {
            #expect(EngineV2MediaContentKey.key(variant, environment: enabled) != key)
        }
        // Invalid geometry, malformed raster length and unbounded metadata
        // refuse rather than hashing a malformed descriptor.
        for invalid in [
            EngineV2MediaContentKey.Descriptor(kind: "", uprightWidth: 1, uprightHeight: 1, frames: 1,
                samplerConfig: "", canonicalUprightRGB8: Data([1, 2, 3])),
            EngineV2MediaContentKey.Descriptor(kind: "image", uprightWidth: 0, uprightHeight: 1, frames: 1,
                samplerConfig: "", canonicalUprightRGB8: Data([1, 2, 3])),
            EngineV2MediaContentKey.Descriptor(kind: "image", uprightWidth: 1, uprightHeight: 0, frames: 1,
                samplerConfig: "", canonicalUprightRGB8: Data([1, 2, 3])),
            EngineV2MediaContentKey.Descriptor(kind: "image", uprightWidth: 1, uprightHeight: 1, frames: 0,
                samplerConfig: "", canonicalUprightRGB8: Data([1, 2, 3])),
            EngineV2MediaContentKey.Descriptor(kind: "image", uprightWidth: 1, uprightHeight: 1, frames: 1,
                samplerConfig: "", canonicalUprightRGB8: Data()),
            // Wrong raster byte count for 2x3x1 RGB8 (needs 18).
            EngineV2MediaContentKey.Descriptor(kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 1,
                samplerConfig: "bilinear", canonicalUprightRGB8: Data([1, 2, 3, 4, 5, 6])),
            EngineV2MediaContentKey.Descriptor(kind: String(repeating: "k", count: 65),
                uprightWidth: 1, uprightHeight: 1, frames: 1,
                samplerConfig: "", canonicalUprightRGB8: Data([1, 2, 3])),
            EngineV2MediaContentKey.Descriptor(kind: "image",
                uprightWidth: 1, uprightHeight: 1, frames: 1,
                samplerConfig: String(repeating: "s", count: 4097), canonicalUprightRGB8: Data([1, 2, 3])),
        ] {
            #expect(EngineV2MediaContentKey.key(invalid, environment: enabled) == nil)
        }
    }

    @Test("memory_only requests never use the shared media prefix key space")
    func zdrIsolation() {
        let closed = PrefixCacheSubmissionPolicy(cachePolicy: .memoryOnly, memoryOnlyTierAvailable: false)
        let ramOnly = PrefixCacheSubmissionPolicy(cachePolicy: .memoryOnly, memoryOnlyTierAvailable: true)
        #expect(!closed.allowsMediaPrefixCacheKeys)
        #expect(!ramOnly.allowsMediaPrefixCacheKeys)
        #expect(!ramOnly.usesSSDTier && ramOnly.usesMemoryOnlyTier)
        let ordinary = PrefixCacheSubmissionPolicy(cachePolicy: .default, memoryOnlyTierAvailable: true)
        #expect(ordinary.allowsMediaPrefixCacheKeys)
        #expect(ordinary.usesSSDTier)
    }
}
