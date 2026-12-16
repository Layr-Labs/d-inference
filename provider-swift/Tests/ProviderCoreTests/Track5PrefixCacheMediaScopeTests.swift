import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

/// Wave 2 Track 5 media prefix cache tenant scoping: fail-closed nil/empty/whitespace-only
/// tenant salt on the provider pre-media plan, tenant-scoped HMAC media keys,
/// and strict descriptor validation.
@Suite("Track 5 prefix cache media tenant scope")
struct Track5PrefixCacheMediaScopeTests {
    private let contract = String(repeating: "b", count: 64)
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

    private func validRaster(width: Int, height: Int, frames: Int) -> Data {
        let count = width * height * frames * 3
        return Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0) })
    }

    private func validDescriptor(
        kind: String = "image", width: Int = 2, height: Int = 3, frames: Int = 1,
        sampler: String = "bilinear"
    ) -> EngineV2MediaContentKey.Descriptor {
        EngineV2MediaContentKey.Descriptor(
            kind: kind, uprightWidth: width, uprightHeight: height, frames: frames,
            samplerConfig: sampler,
            canonicalUprightRGB8: validRaster(width: width, height: height, frames: frames))
    }

    private func makePlan(
        cacheSalt: String?,
        environment: [String: String],
        spans: [CBv2ImageSpan] = [CBv2ImageSpan(tokenOffset: 8, length: 2)],
        embeddings: [MLXArray]? = nil,
        blockSize: Int = 4
    ) throws -> MediaPrefixBlockKeyPlan? {
        try EngineV2MediaPrefixCacheKeys.plan(
            spans: spans, spanKinds: Array(repeating: .image, count: spans.count),
            embeddings: embeddings ?? [embedding([1, 2, 3, 4], spanLength: 2)],
            deepstackEmbeddings: [], attention: .causal,
            positionState: positions(length: 12), cacheSalt: cacheSalt,
            promptContractID: contract, blockSize: blockSize, environment: environment)
    }

    private func preparedSubmission() -> EngineV2VisionPrefill.PreparedSubmission {
        EngineV2VisionPrefill.PreparedSubmission(
            promptTokens: tokens(10),
            spans: [CBv2ImageSpan(tokenOffset: 8, length: 2)],
            embeddings: [embedding([1, 2, 3, 4], spanLength: 2)],
            spanKinds: [.image], deepstackEmbeddings: [], attention: .causal,
            positionState: positions(length: 12), mediaKind: .image)
    }

    @Test("flag on rejects nil and empty tenant salt for plan and prepared submissions")
    func missingTenantSaltFailsClosed() throws {
        #expect(EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt
            == EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt)
        for salt in [nil, "", " ", "\n\t"] as [String?] {
            #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt) {
                _ = try makePlan(cacheSalt: salt, environment: enabled)
            }
            #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt) {
                _ = try preparedSubmission().mediaPrefixCacheKeyPlan(
                    cacheSalt: salt, promptContractID: contract, blockSize: 4,
                    environment: enabled)
            }
        }
        // Fail closed before geometry/array validation when the salt is absent.
        #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt) {
            _ = try makePlan(
                cacheSalt: nil, environment: enabled, spans: [], embeddings: [])
        }
    }

    @Test("flag off returns nil untouched for missing salt and invalid geometry")
    func flagOffReturnsNilUntouched() throws {
        for salt in [nil, "", "tenant-a"] as [String?] {
            let plan = try makePlan(cacheSalt: salt, environment: [:])
            #expect(plan == nil)
            let preparedPlan = try preparedSubmission().mediaPrefixCacheKeyPlan(
                cacheSalt: salt, promptContractID: contract, blockSize: 4,
                environment: [:])
            #expect(preparedPlan == nil)
        }
        let invalidPlan = try makePlan(
            cacheSalt: nil, environment: [:], spans: [], embeddings: [])
        #expect(invalidPlan == nil)
    }

    @Test("non-empty tenant salt keeps v1 parity and distinct salts derive distinct keys")
    func tenantSaltV1Parity() throws {
        let planA = try #require(try makePlan(cacheSalt: "tenant-a", environment: enabled))
        let planB = try #require(try makePlan(cacheSalt: "tenant-b", environment: enabled))
        #expect(planA.prefixScope == "tenant-a")
        #expect(planB.prefixScope == "tenant-b")
        #expect(planA.prefixChainHashes(tokens: tokens(10), promptContractID: contract)
            == CBv2BlockHasher(blockSize: 4, promptContractID: contract, scopeID: "tenant-a")
                .chainHashes(tokens: tokens(10), maxBlocks: 2))
        #expect(planA.prefixChainHashes(tokens: tokens(10), promptContractID: contract)
            != planB.prefixChainHashes(tokens: tokens(10), promptContractID: contract))

        let preparedPlan = try #require(try preparedSubmission().mediaPrefixCacheKeyPlan(
            cacheSalt: "tenant-a", promptContractID: contract, blockSize: 4,
            environment: enabled))
        #expect(preparedPlan == planA)
    }

    @Test("tenant-scoped key is gated, deterministic and tenant separated")
    func tenantScopedKeyBehavior() throws {
        #expect(EngineV2MediaContentKey.tenantScopedDomain == "darkbloom.media-content-key.tenant.v1")
        let descriptor = validDescriptor()
        #expect(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-a", environment: [:]) == nil)
        #expect(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-a",
            environment: [EngineV2MediaPrefixCacheKeys.environmentKey: "0"]) == nil)
        #expect(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: nil, environment: enabled) == nil)
        #expect(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "", environment: enabled) == nil)
        #expect(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: " \t", environment: enabled) == nil)

        let rawKey = try #require(EngineV2MediaContentKey.key(descriptor, environment: enabled))
        let scopedA = try #require(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-a", environment: enabled))
        let scopedARepeat = try #require(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-a", environment: enabled))
        let scopedB = try #require(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-b", environment: enabled))
        #expect(scopedA.count == 32)
        #expect(scopedA == scopedARepeat)
        #expect(scopedA != scopedB)
        #expect(scopedA != rawKey)

        // Independent oracle: HMAC-SHA256(tenantSalt UTF-8, domain ‖ raw 32-byte key).
        var message = Data("darkbloom.media-content-key.tenant.v1".utf8)
        message.append(rawKey)
        let expected = Data(HMAC<SHA256>.authenticationCode(
            for: message, using: SymmetricKey(data: Data("tenant-a".utf8))))
        #expect(scopedA == expected)
    }

    @Test("descriptor validation rejects malformed raster, overflow and oversized fields")
    func descriptorValidation() throws {
        let base = validDescriptor()
        let rawKey = try #require(EngineV2MediaContentKey.key(base, environment: enabled))
        let scopedKey = try #require(EngineV2MediaContentKey.tenantScopedKey(
            base, tenantSalt: "tenant-a", environment: enabled))
        #expect(rawKey.count == 32)
        #expect(scopedKey.count == 32)

        // Malformed raster byte counts for a 2x3x1 RGB8 raster (18 bytes).
        let raster = validRaster(width: 2, height: 3, frames: 1)
        for count in [0, 6, 17, 19, 36] {
            let descriptor = EngineV2MediaContentKey.Descriptor(
                kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 1,
                samplerConfig: "bilinear",
                canonicalUprightRGB8: Data(raster.prefix(count)))
            #expect(EngineV2MediaContentKey.key(descriptor, environment: enabled) == nil,
                "raster count \(count)")
            #expect(EngineV2MediaContentKey.tenantScopedKey(
                descriptor, tenantSalt: "tenant-a", environment: enabled) == nil,
                "raster count \(count)")
        }

        // Overflowing geometry must be rejected without trapping.
        let maxU32 = Int(UInt32.max)
        for descriptor in [
            EngineV2MediaContentKey.Descriptor(
                kind: "image", uprightWidth: maxU32, uprightHeight: maxU32, frames: 1,
                samplerConfig: "bilinear", canonicalUprightRGB8: Data([1])),
            EngineV2MediaContentKey.Descriptor(
                kind: "image", uprightWidth: maxU32, uprightHeight: maxU32, frames: maxU32,
                samplerConfig: "bilinear", canonicalUprightRGB8: Data([1])),
            EngineV2MediaContentKey.Descriptor(
                kind: "image", uprightWidth: Int.max, uprightHeight: 2, frames: 1,
                samplerConfig: "bilinear", canonicalUprightRGB8: Data([1])),
        ] {
            #expect(EngineV2MediaContentKey.key(descriptor, environment: enabled) == nil)
            #expect(EngineV2MediaContentKey.tenantScopedKey(
                descriptor, tenantSalt: "tenant-a", environment: enabled) == nil)
        }

        // Kind is non-empty and at most 64 UTF-8 bytes.
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(kind: ""), environment: enabled) == nil)
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(kind: String(repeating: "a", count: 64)),
            environment: enabled) != nil)
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(kind: String(repeating: "a", count: 65)),
            environment: enabled) == nil)
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(kind: String(repeating: "é", count: 32)),
            environment: enabled) != nil)
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(kind: String(repeating: "é", count: 33)),
            environment: enabled) == nil)

        // Sampler config is at most 4096 UTF-8 bytes.
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(sampler: String(repeating: "s", count: 4096)),
            environment: enabled) != nil)
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(sampler: String(repeating: "s", count: 4097)),
            environment: enabled) == nil)
        #expect(EngineV2MediaContentKey.tenantScopedKey(
            validDescriptor(sampler: String(repeating: "s", count: 4097)),
            tenantSalt: "tenant-a", environment: enabled) == nil)
        #expect(EngineV2MediaContentKey.key(
            validDescriptor(sampler: String(repeating: "é", count: 2049)),
            environment: enabled) == nil)
    }

    @Test("plan and hashing fail closed on out-of-range geometry, block size and tokens")
    func boundsFailClosed() throws {
        #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry) {
            _ = try makePlan(cacheSalt: "tenant-a", environment: enabled, blockSize: Int(UInt32.max) + 1)
        }
        #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry) {
            _ = try makePlan(
                cacheSalt: "tenant-a", environment: enabled,
                spans: [CBv2ImageSpan(tokenOffset: Int(UInt32.max) + 1, length: 2)])
        }
        #expect(throws: EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry) {
            _ = try makePlan(
                cacheSalt: "tenant-a", environment: enabled,
                spans: [CBv2ImageSpan(tokenOffset: 1, length: Int.max)])
        }
        let plan = try #require(try makePlan(cacheSalt: "tenant-a", environment: enabled))
        let tooLarge = (0 ..< 10).map { $0 == 0 ? Int(UInt32.max) + 1 : 11 + $0 }
        #expect(plan.prefixChainHashes(tokens: tooLarge, promptContractID: contract).isEmpty)
        #expect(plan.prefixChainHashes(tokens: tokens(10), promptContractID: contract).count == 2)
    }

    @Test("tenant-scoped key matches frozen cross-repo golden vectors")
    func tenantScopedKeyGoldenVectors() throws {
        func hex(_ data: Data) -> String {
            data.map { String(format: "%02x", $0) }.joined()
        }
        let descriptor = validDescriptor()
        let raw = try #require(EngineV2MediaContentKey.key(descriptor, environment: enabled))
        #expect(hex(raw) == "3d146fbb00df1b06fe03d42b18dff3637ccaa231a20ad64ff8f7f9e6cb894746")
        let tenantA = try #require(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-a", environment: enabled))
        #expect(hex(tenantA) == "e481943a702a735d6b0283a3fc25ef7cb3f8b12bd54ff76d610d959cf5147c8c")
        let tenantB = try #require(EngineV2MediaContentKey.tenantScopedKey(
            descriptor, tenantSalt: "tenant-b", environment: enabled))
        #expect(hex(tenantB) == "337bb5b0a460ecaf1e6efcddd211a741112a3d46effee1e9eaecfa0f8489dfdc")

        // The shared derivation rejects the same invalid descriptors as `key`.
        for invalid in [
            validDescriptor(kind: ""),
            validDescriptor(kind: String(repeating: "é", count: 33)),
            validDescriptor(sampler: String(repeating: "s", count: 4097)),
            EngineV2MediaContentKey.Descriptor(
                kind: "image", uprightWidth: 2, uprightHeight: 3, frames: 1,
                samplerConfig: "bilinear", canonicalUprightRGB8: Data([1, 2, 3])),
        ] {
            #expect(EngineV2MediaContentKey.key(invalid, environment: enabled) == nil)
            #expect(EngineV2MediaContentKey.tenantScopedKey(
                invalid, tenantSalt: "tenant-a", environment: enabled) == nil)
        }
    }
}
