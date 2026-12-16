import CryptoKit
import Foundation
import MLX
import MLXLMCommon

/// Restores the media binding from 317205e53. Token IDs remain in the
/// ordinary chain; this commits every evaluated out-of-band input that can
/// change recurrent state. It never logs or persists media plaintext.
enum EngineV2HybridPrefixIdentityBuilder {
    enum Failure: Error, Equatable { case invalidGeometry, missingTenantSalt }
    private static let domain = "darkbloom.engine-v2.media-prefix.v1"
    private static let canonicalDomain = "darkbloom.engine-v2.media-prefix.qwen4-linear-tail.v2"

    static func make(
        spans: [CBv2ImageSpan], spanKinds: [EngineV2VisionPrefill.SpanKind],
        embeddings: [MLXArray], deepstackEmbeddings: [[MLXArray]],
        attention: CBv2MultimodalAttention, positionState: CBv2PositionState?,
        canonicalQwen4TextTail: Bool = false
    ) throws -> CBv2HybridPrefixIdentity {
        guard !spans.isEmpty, spans.count == spanKinds.count,
            spans.count == embeddings.count,
            deepstackEmbeddings.allSatisfy({ $0.count == spans.count }),
            spans.allSatisfy({ $0.tokenOffset >= 0 && $0.length > 0 })
        else { throw Failure.invalidGeometry }
        for index in spans.indices {
            let array = embeddings[index]
            guard array.ndim == 3, array.dim(0) == 1,
                array.dim(1) == spans[index].length, array.dim(2) > 0,
                deepstackEmbeddings.allSatisfy({ level in
                    let value = level[index]
                    return value.shape == array.shape
                })
            else { throw Failure.invalidGeometry }
        }
        let canonicalLength = canonicalQwen4TextTail && attention == .causal
            ? canonicalPositionLength(spans: spans, state: positionState) : nil
        var encoder = Encoder()
        encoder.append(canonicalLength == nil ? Self.domain : Self.canonicalDomain)
        encoder.append(UInt64(attention == .causal ? 1 : 2))
        encoder.append(UInt64(spans.count))
        for index in spans.indices {
            encoder.append(UInt64(spanKinds[index] == .image ? 1 : 2))
            encoder.append(spans[index].tokenOffset)
            encoder.append(spans[index].length)
            encoder.append(embeddings[index])
        }
        encoder.append(UInt64(deepstackEmbeddings.count))
        for level in deepstackEmbeddings {
            encoder.append(UInt64(level.count))
            for embedding in level { encoder.append(embedding) }
        }
        if let positionState {
            encoder.append(UInt64(1))
            encoder.append(positionState.axisCount)
            encoder.append(canonicalLength ?? positionState.promptLength)
            encoder.append(UInt64(positionState.decodeDeltas.count))
            for delta in positionState.decodeDeltas { encoder.append(delta) }
            if let canonicalLength {
                encoder.append(positionState.promptSlice(0 ..< canonicalLength))
            } else {
                encoder.append(positionState.promptPositionIds)
            }
        } else { encoder.append(UInt64(0)) }
        return try CBv2HybridPrefixIdentity(digest: encoder.finalize())
    }

    private static func canonicalPositionLength(
        spans: [CBv2ImageSpan], state: CBv2PositionState?
    ) -> Int? {
        guard let state, state.axisCount == 3, state.decodeDeltas.count == 1,
            state.promptPositionIds.dtype == .int32 || state.promptPositionIds.dtype == .int64
        else { return nil }
        var ranges: [Range<Int>] = []
        for span in spans {
            let (end, overflow) = span.tokenOffset.addingReportingOverflow(span.length)
            guard !overflow, span.tokenOffset >= 0, span.length > 0 else { return nil }
            ranges.append(span.tokenOffset ..< end)
        }
        if state.promptPositionIds.dtype == .int32 {
            return Qwen4CanonicalMediaPositions.prefixLength(
                positions: state.promptPositionIds.asArray(Int32.self), axes: state.axisCount,
                promptLength: state.promptLength, mediaRanges: ranges,
                decodeDelta: state.decodeDeltas[0])
        }
        return Qwen4CanonicalMediaPositions.prefixLength(
            positions: state.promptPositionIds.asArray(Int64.self), axes: state.axisCount,
            promptLength: state.promptLength, mediaRanges: ranges,
            decodeDelta: state.decodeDeltas[0])
    }

    fileprivate struct Encoder {
        private var hasher = SHA256()
        mutating func append(_ value: String) {
            let data = Data(value.utf8)
            append(UInt64(data.count)); hasher.update(data: data)
        }
        mutating func append(_ value: Int) {
            precondition(value >= 0)
            append(UInt64(value))
        }
        mutating func append(_ value: Int32) { append(UInt64(UInt32(bitPattern: value))) }
        mutating func append(_ value: UInt64) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { hasher.update(data: Data($0)) }
        }
        mutating func append(_ array: MLXArray) {
            append(UInt64(array.ndim))
            for dimension in array.shape { append(dimension) }
            append(String(describing: array.dtype))
            // Empty arrays have no native pointer; preserve their typed shape
            // without invoking the historical empty-asData invalid access.
            let bytes = array.size == 0 ? Data() : array.asData(access: .copy).data
            append(UInt64(bytes.count)); hasher.update(data: bytes)
        }
        mutating func finalize() -> Data { Data(hasher.finalize()) }
    }
}

/// `DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` (default OFF; explicit
/// `1`/`true`/`yes`/`on` enables): provider-side per-block key derivation for
/// the text/system blocks that precede the first media span of a multimodal
/// prompt, plus the shared `MediaContentKey` descriptor derivation. With the
/// switch off every entry point returns nil before touching any array or
/// bytes, so the parent media cache keys remain byte-identical.
///
/// The engine's cached checkpoint identity is bound to the whole media set
/// (`CBv2Request.checkpointCacheSalt == hybridPrefixIdentity.binding(cacheSalt:)`
/// and `CBv2BlockHasher` folds that scope into every block), so a changed
/// image changes the salt of pre-media text blocks too.
///
/// PROPOSAL ONLY — not a shared/agreed format: this provider-side derivation
/// is not interoperable with T4-MLX's landed media chain (`mediaDomain`
/// `darkbloom.prefix-block-chain.v2.media` plus its 36-byte extra key) or
/// T4-PLAT's HMAC media prefix keys. No shared golden vectors or negotiated
/// contract exist yet; the version label `darkbloom-block-chain-v2-media` here
/// names the proposal and must be aligned by the owners before enabling this
/// together with the SDK media flag. The provider plan:
/// * exposes `prefixChainHashes` as the v1 hasher with the original tenant
///   `cacheSalt` scope (nil/empty/whitespace-only salt fails closed), so pre-media block keys
///   and lookup tags match the parent v1 chain byte-for-byte;
/// * keeps every block containing or following a media span on the parent
///   media-bound `mediaBoundScope` — post-media keys do NOT match the SDK v2
///   chain;
/// * carries ordered evaluated-embedding chunk digests and a provider-internal
///   content-descriptor proposal, never pixels or plaintext.
///
/// The plan is unwired derivation only: no production caller uses it and the
/// store lookup paths are unchanged. With the flag off every entry point
/// returns nil before inspecting inputs; nothing here changes
/// `cacheSalt`/`checkpointCacheSalt` or `promptContractID`.
enum EngineV2MediaPrefixCacheKeys {
    static let environmentKey = "DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS"
    /// Proposed version label (not agreed with T4-MLX/T4-PLAT).
    static let mediaBlockChainVersion = "darkbloom-block-chain-v2-media"
    private static let chunkDomain = "darkbloom.media-embedding-chunk.v1"

    /// Unset, empty, or any non-affirmative value is off.
    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return ["1", "true", "yes", "on"].contains(raw)
    }

    static func plan(
        spans: [CBv2ImageSpan], spanKinds: [EngineV2VisionPrefill.SpanKind],
        embeddings: [MLXArray], deepstackEmbeddings: [[MLXArray]],
        attention: CBv2MultimodalAttention, positionState: CBv2PositionState?,
        cacheSalt: String?, promptContractID: String,
        blockSize: Int = PrefixCachePolicy.blockSize,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> MediaPrefixBlockKeyPlan? {
        guard isEnabled(environment: environment) else { return nil }
        // Media prefix keys are shared-cache scoped: nil, empty or whitespace-only
        // tenant salt fails closed before inspecting geometry or arrays instead
        // of falling into a legacy unscoped namespace.
        guard let cacheSalt,
            !cacheSalt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw EngineV2HybridPrefixIdentityBuilder.Failure.missingTenantSalt
        }
        try validateGeometry(
            spans: spans, spanKinds: spanKinds, embeddings: embeddings,
            deepstackEmbeddings: deepstackEmbeddings)
        guard blockSize > 0, UInt64(blockSize) <= UInt64(UInt32.max),
            !promptContractID.isEmpty,
            UInt64(Data(promptContractID.utf8).count) <= UInt64(UInt32.max),
            UInt64(Data(cacheSalt.utf8).count) <= UInt64(UInt32.max)
        else {
            throw EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry
        }
        let firstMediaTokenOffset = spans.map(\.tokenOffset).min() ?? 0
        // Integer floor division: block i covers [i*blockSize, (i+1)*blockSize).
        // A block ending exactly at the first media offset is wholly pre-media;
        // a block holding the first media token is not.
        let prefixBlockCount = firstMediaTokenOffset / blockSize
        guard prefixBlockCount > 0 else { return nil }
        let prefixTokenCount = prefixBlockCount * blockSize
        var positionDigest: Data?
        if let positionState {
            guard positionState.axisCount > 0, positionState.promptLength >= prefixTokenCount else {
                return nil
            }
            var positions = EngineV2HybridPrefixIdentityBuilder.Encoder()
            positions.append(UInt64(positionState.axisCount))
            positions.append(positionState.promptSlice(0 ..< prefixTokenCount))
            positionDigest = positions.finalize()
        }
        // Parent v1 chain scope verbatim: pre-media blocks must hash exactly as
        // darkbloom-block-chain-v1 (`CBv2BlockHasher` scopeID = tenant salt).
        let prefixScope = cacheSalt
        let chunks = try mediaChunkDigests(
            spans: spans, spanKinds: spanKinds, embeddings: embeddings,
            deepstackEmbeddings: deepstackEmbeddings, positionState: positionState)
        return MediaPrefixBlockKeyPlan(
            blockSize: blockSize, firstMediaTokenOffset: firstMediaTokenOffset,
            prefixBlockCount: prefixBlockCount, prefixTokenCount: prefixTokenCount,
            prefixScope: prefixScope,
            attentionContract: attention == .causal ? 1 : 2,
            preMediaPositionDigest: positionDigest,
            mediaChunkDigests: chunks)
    }

    /// Deterministic provider-side content address of each evaluated media
    /// chunk: span kind, placement, evaluated embedding, every DeepStack level
    /// and, when the request carries positions, that span's prompt-position
    /// rows. Separate from the provider-internal `EngineV2MediaContentKey`
    /// proposal below (this one is model-bound and available after evaluation;
    /// that one is canonical raster content at ingest) and not interoperable
    /// with T4-MLX's landed media chain. Never retains or logs pixels or tensor
    /// plaintext beyond the digest.
    static func mediaChunkDigests(
        spans: [CBv2ImageSpan], spanKinds: [EngineV2VisionPrefill.SpanKind],
        embeddings: [MLXArray], deepstackEmbeddings: [[MLXArray]],
        positionState: CBv2PositionState? = nil
    ) throws -> [Data] {
        try validateGeometry(
            spans: spans, spanKinds: spanKinds, embeddings: embeddings,
            deepstackEmbeddings: deepstackEmbeddings)
        var result: [Data] = []
        result.reserveCapacity(spans.count)
        for index in spans.indices {
            var chunk = EngineV2HybridPrefixIdentityBuilder.Encoder()
            chunk.append(chunkDomain)
            chunk.append(UInt64(spanKinds[index] == .image ? 1 : 2))
            chunk.append(spans[index].tokenOffset)
            chunk.append(spans[index].length)
            chunk.append(embeddings[index])
            chunk.append(UInt64(deepstackEmbeddings.count))
            for level in deepstackEmbeddings { chunk.append(level[index]) }
            if let positionState {
                let (end, overflow) = spans[index].tokenOffset
                    .addingReportingOverflow(spans[index].length)
                guard !overflow, end <= positionState.promptLength else {
                    throw EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry
                }
                chunk.append(UInt64(1))
                chunk.append(positionState.promptSlice(spans[index].tokenOffset ..< end))
            } else {
                chunk.append(UInt64(0))
            }
            result.append(chunk.finalize())
        }
        return result
    }

    private static func validateGeometry(
        spans: [CBv2ImageSpan], spanKinds: [EngineV2VisionPrefill.SpanKind],
        embeddings: [MLXArray], deepstackEmbeddings: [[MLXArray]]
    ) throws {
        guard !spans.isEmpty, spans.count == spanKinds.count,
            spans.count == embeddings.count,
            deepstackEmbeddings.allSatisfy({ $0.count == spans.count }),
            spans.allSatisfy({ span in
                let (_, overflow) = span.tokenOffset.addingReportingOverflow(span.length)
                return span.tokenOffset >= 0 && span.length > 0 && !overflow
                    && UInt64(span.tokenOffset) <= UInt64(UInt32.max)
                    && UInt64(span.length) <= UInt64(UInt32.max)
            })
        else { throw EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry }
        for index in spans.indices {
            let array = embeddings[index]
            guard array.ndim == 3, array.dim(0) == 1,
                array.dim(1) == spans[index].length, array.dim(2) > 0,
                deepstackEmbeddings.allSatisfy({ level in
                    let value = level[index]
                    return value.shape == array.shape
                })
            else { throw EngineV2HybridPrefixIdentityBuilder.Failure.invalidGeometry }
        }
    }
}

/// Per-block key plan for one media prompt. `prefixChainHashes` and `blockHash`
/// derive provider-side keys without mutating the request's media-bound scope.
struct MediaPrefixBlockKeyPlan: Sendable, Equatable {
    let blockSize: Int
    let firstMediaTokenOffset: Int
    /// Whole blocks wholly before the first media span.
    let prefixBlockCount: Int
    let prefixTokenCount: Int
    /// Original authenticated non-empty tenant scope (`cacheSalt`) used
    /// verbatim as the v1 `CBv2BlockHasher.scopeID` for pre-media blocks.
    let prefixScope: String
    /// 1 for `.causal`, 2 for `.bidirectionalSpans`; plan metadata only, not
    /// folded into the v1 pre-media block hashes.
    let attentionContract: UInt8
    /// Digest of the pre-media prompt-position slice for audit/v2 binding;
    /// nil when the request has no out-of-band positions.
    let preMediaPositionDigest: Data?
    /// Evaluated-embedding chunk addresses, in span order.
    let mediaChunkDigests: [Data]

    /// The salt for block `blockIndex`: the pre-media prefix scope before the
    /// first media span, the parent media-bound scope at and after it.
    func scope(blockIndex: Int, mediaBoundScope: String) -> String {
        precondition(blockIndex >= 0)
        return blockIndex < prefixBlockCount ? prefixScope : mediaBoundScope
    }

    /// Chain hashes for the pre-media blocks only, byte-identical to
    /// `darkbloom-block-chain-v1` for the same promptContractID, tenant scope
    /// and tokens; media content never changes them. Empty when the prompt has
    /// fewer tokens than the whole pre-media prefix.
    func prefixChainHashes(tokens: [Int], promptContractID: String) -> [Data] {
        guard tokens.count >= prefixTokenCount, prefixBlockCount > 0,
            UInt64(blockSize) <= UInt64(UInt32.max),
            tokens.allSatisfy({ $0 >= 0 && UInt64($0) <= UInt64(UInt32.max) }),
            UInt64(Data(promptContractID.utf8).count) <= UInt64(UInt32.max),
            UInt64(Data(prefixScope.utf8).count) <= UInt64(UInt32.max)
        else { return [] }
        let hasher = CBv2BlockHasher(
            blockSize: blockSize, promptContractID: promptContractID, scopeID: prefixScope)
        return hasher.chainHashes(tokens: tokens, maxBlocks: prefixBlockCount)
    }

    /// One full block hash under the scope selected by `blockIndex`. Pre-media
    /// blocks match v1 byte-for-byte; blocks at/after the first media span use
    /// the parent media-bound scope. This is NOT the T4-MLX v2 media chain and
    /// must not be enabled alongside its media flag until the shared contract
    /// and golden vectors land.
    func blockHash(
        parent: Data?, blockTokens: ArraySlice<Int>, blockIndex: Int,
        mediaBoundScope: String, promptContractID: String
    ) -> Data {
        let hasher = CBv2BlockHasher(
            blockSize: blockSize, promptContractID: promptContractID,
            scopeID: scope(blockIndex: blockIndex, mediaBoundScope: mediaBoundScope))
        return hasher.blockHash(parent: parent, blockTokens: blockTokens, blockIndex: blockIndex)
    }
}

extension EngineV2VisionPrefill.PreparedSubmission {
    /// Provider-side pre-media prefix key plan. Nil while the switch is off.
    func mediaPrefixCacheKeyPlan(
        cacheSalt: String?, promptContractID: String,
        blockSize: Int = PrefixCachePolicy.blockSize,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> MediaPrefixBlockKeyPlan? {
        try EngineV2MediaPrefixCacheKeys.plan(
            spans: spans, spanKinds: spanKinds, embeddings: embeddings,
            deepstackEmbeddings: deepstackEmbeddings, attention: attention,
            positionState: positionState, cacheSalt: cacheSalt,
            promptContractID: promptContractID, blockSize: blockSize,
            environment: environment)
    }
}

/// Provider-internal media content descriptor proposal — NOT the T4-PLAT /
/// T4-MLX format and not a shared contract: T4-PLAT uses its HMAC media-prefix
/// keys and T4-MLX's landed chain uses a different media domain and extra key.
/// No shared golden vectors exist; coordinate through the owners before using
/// this descriptor cross-repo. Proposal:
///
///     MediaContentKey = SHA256("darkbloom.media-content.v1"
///                              ‖ kind ‖ upright width ‖ height
///                              ‖ frames/sampler cfg
///                              ‖ SHA256(canonical upright RGB8 raster))
///
/// Binary framing (u32 big-endian, matching the block hasher's network-order
/// integers and length-prefixed strings): raw domain bytes; u32be byte length
/// + `kind` UTF-8 (bounded to 64 bytes); u32be upright width; u32be upright
/// height; u32be frame count; u32be byte length + `samplerConfig` UTF-8
/// (bounded to 4096 bytes); 32 raw bytes of SHA256(canonical upright RGB8
/// raster). The raster length must equal width * height * frames * 3; it is
/// hashed immediately and never logged, retained, cached or persisted by this
/// type.
///
/// A deterministic content address is tenant-independent and must never be
/// persisted or shared unscoped. `tenantScopedKey` is the tenant-scoped shared
/// media key derivation: HMAC-SHA256 keyed by the tenant salt over
/// `darkbloom.media-content-key.tenant.v1` followed directly by the 32-byte raw
/// content key (no length prefix between them), failing closed on nil/empty/whitespace-only
/// salt. Both `key` and `tenantScopedKey` return nil while
/// `DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS` is off, so the ingest path runs
/// unchanged by default. The plan is unwired; descriptor capture in media
/// ingest and store lookup adoption remain open.
enum EngineV2MediaContentKey {
    static let domain = "darkbloom.media-content.v1"
    static let tenantScopedDomain = "darkbloom.media-content-key.tenant.v1"

    struct Descriptor: Sendable, Equatable {
        let kind: String
        let uprightWidth: Int
        let uprightHeight: Int
        let frames: Int
        let samplerConfig: String
        /// Canonical upright RGB8 raster bytes (all frames). Hashed, never
        /// retained or logged.
        let canonicalUprightRGB8: Data
    }

    static func key(
        _ descriptor: Descriptor,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Data? {
        guard EngineV2MediaPrefixCacheKeys.isEnabled(environment: environment) else { return nil }
        return underlyingKey(descriptor)
    }

    /// Shared/persisted media key: HMAC-SHA256 under the tenant salt over
    /// `tenantScopedDomain` followed directly by the 32-byte raw content key.
    /// Nil while the switch is off, on nil/empty/whitespace-only `tenantSalt`,
    /// or on an invalid descriptor.
    static func tenantScopedKey(
        _ descriptor: Descriptor, tenantSalt: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Data? {
        guard EngineV2MediaPrefixCacheKeys.isEnabled(environment: environment),
            let tenantSalt,
            !tenantSalt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let rawKey = underlyingKey(descriptor)
        else { return nil }
        var message = Data(tenantScopedDomain.utf8)
        message.append(rawKey)
        return Data(HMAC<SHA256>.authenticationCode(
            for: message, using: SymmetricKey(data: Data(tenantSalt.utf8))))
    }

    private static let maximumKindBytes = 64
    private static let maximumSamplerConfigBytes = 4096

    /// Raw derivation behind the default-off `key` entry point.
    private static func underlyingKey(_ descriptor: Descriptor) -> Data? {
        guard descriptor.uprightWidth > 0, descriptor.uprightHeight > 0,
            descriptor.frames > 0,
            UInt64(descriptor.uprightWidth) <= UInt64(UInt32.max),
            UInt64(descriptor.uprightHeight) <= UInt64(UInt32.max),
            UInt64(descriptor.frames) <= UInt64(UInt32.max),
            !descriptor.kind.isEmpty, !descriptor.canonicalUprightRGB8.isEmpty
        else { return nil }
        let kindBytes = Data(descriptor.kind.utf8)
        let samplerBytes = Data(descriptor.samplerConfig.utf8)
        guard kindBytes.count <= maximumKindBytes,
            samplerBytes.count <= maximumSamplerConfigBytes
        else { return nil }
        let (pixels, pixelsOverflow) = UInt64(descriptor.uprightWidth)
            .multipliedReportingOverflow(by: UInt64(descriptor.uprightHeight))
        let (framePixels, frameOverflow) = pixels
            .multipliedReportingOverflow(by: UInt64(descriptor.frames))
        let (expectedBytes, byteOverflow) = framePixels.multipliedReportingOverflow(by: 3)
        guard !pixelsOverflow, !frameOverflow, !byteOverflow,
            expectedBytes == UInt64(descriptor.canonicalUprightRGB8.count)
        else { return nil }
        var input = Data()
        input.append(Data(domain.utf8))
        appendLengthPrefixed(kindBytes, to: &input)
        appendUInt32(UInt32(descriptor.uprightWidth), to: &input)
        appendUInt32(UInt32(descriptor.uprightHeight), to: &input)
        appendUInt32(UInt32(descriptor.frames), to: &input)
        appendLengthPrefixed(samplerBytes, to: &input)
        input.append(Data(SHA256.hash(data: descriptor.canonicalUprightRGB8)))
        return Data(SHA256.hash(data: input))
    }

    private static func appendLengthPrefixed(_ value: Data, to output: inout Data) {
        appendUInt32(UInt32(value.count), to: &output)
        output.append(value)
    }

    private static func appendUInt32(_ value: UInt32, to output: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { output.append(contentsOf: $0) }
    }
}
