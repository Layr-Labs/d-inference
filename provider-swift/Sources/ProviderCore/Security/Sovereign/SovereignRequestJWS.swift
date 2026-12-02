#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - register.request_signing

/// `register.request_signing`: advertises this build's pinned coordinator
/// request-signing Ed25519 keys (RFC 7638 JWK thumbprints), optional
/// `require_signature`, and measured `clock_skew_ms` so `darkbloom-platform`
/// signs `inference_request` frames with a `signed_request` JWS this build
/// accepts and enforces `RequestSigningSkewStop`.
/// Mirrors `ProviderRequestSigning` in `darkbloom-platform/coordinator/protocol/request_signing.go`.
public struct ProviderRequestSigning: Codable, Sendable, Equatable {
    public struct Pin: Codable, Sendable, Equatable {
        /// 43-char unpadded base64url RFC 7638 JWK thumbprint (SHA-256).
        public let keyID: String
        /// Optional expiry in Unix ms; nil/omitted (or 0 in Go) when unreported.
        public let expiresAtMs: Int64?

        public init(keyID: String, expiresAtMs: Int64? = nil) {
            self.keyID = keyID
            self.expiresAtMs = (expiresAtMs ?? 0) > 0 ? expiresAtMs : nil
        }

        enum CodingKeys: String, CodingKey {
            case keyID = "kid"
            case expiresAtMs = "expires_at_ms"
        }
    }

    public let keys: [Pin]
    public let requireSignature: Bool?
    public let clockSkewMs: Int64?

    public init(keys: [Pin], requireSignature: Bool? = nil, clockSkewMs: Int64? = nil) {
        self.keys = keys
        self.requireSignature = requireSignature == true ? true : nil
        self.clockSkewMs = (clockSkewMs ?? 0) != 0 ? clockSkewMs : nil
    }

    enum CodingKeys: String, CodingKey {
        case keys
        case requireSignature = "require_signature"
        case clockSkewMs = "clock_skew_ms"
    }

    /// Builds `register.request_signing` from a `CoordinatorRequestVerifier`'s
    /// non-expired pinned Ed25519 keys, or returns `nil` when none remain.
    public static func from(
        verifier: CoordinatorRequestVerifier,
        requireSignature: Bool = false,
        clockSkewMs: Int64? = nil,
        now: Date = Date()
    ) -> ProviderRequestSigning? {
        guard !verifier.keys.isEmpty else { return nil }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        let pins = verifier.keys.values
            .compactMap { key -> Pin? in
                let kid = SovereignRequestJWS.keyID(of: key)
                let expiry = verifier.keyExpiries[kid]
                if let expiry, expiry <= nowMs { return nil }
                return Pin(keyID: kid, expiresAtMs: expiry)
            }
            .sorted { $0.keyID < $1.keyID }
        guard !pins.isEmpty else { return nil }
        return ProviderRequestSigning(
            keys: Array(pins.prefix(8)),
            requireSignature: requireSignature ? true : nil,
            clockSkewMs: clockSkewMs
        )
    }
}

// MARK: - SignedInferenceRequest (JWS Payload)

/// Payload of `inference_request.signed_request` compact Ed25519 JWS.
/// Matches `SignedInferenceRequest` in `darkbloom-platform/coordinator/protocol/request_signing.go`
/// and all 38 shared `request-signing-vectors.json` vectors.
///
/// Lenient decoding for optional auxiliary fields (`prompt_work`, `cache_scope`,
/// `gemma_prompt_contract`): empty `{}` / malformed `"x"` `prompt_work`, empty
/// `""` `cache_scope`, and `0` / malformed `"two"` `gemma_prompt_contract` decode
/// as `nil` (absent) rather than rejecting the whole payload.
public struct SignedInferenceRequest: Codable, Sendable, Equatable {
    public var issuedAtMs: Int64
    public var requestId: String
    public var serviceReservationID: String?
    public var model: String
    /// Standard base64 of the provider's raw 32-byte X25519 public key.
    public var recipientPublicKey: String
    /// Standard base64 of `SHA256(rawSenderPubKey32 || rawCiphertext)`.
    public var sealedBodySha256: String
    public var firstContentBudgetMs: Int64?
    public var promptWork: PromptWork?
    public var cacheReceiptNonce: String?
    public var cacheScope: String?
    public var prefixCacheProtocol: Int?
    public var cacheReceiptBoundaryMode: String?
    public var cacheRepeatedPrefixTokens: Int?
    public var toolSchemaMetadataProtocol: Int?
    public var gemmaPromptContract: Int?

    public init(
        issuedAtMs: Int64,
        requestId: String,
        serviceReservationID: String? = nil,
        model: String,
        recipientPublicKey: String,
        sealedBodySha256: String,
        firstContentBudgetMs: Int64? = nil,
        promptWork: PromptWork? = nil,
        cacheReceiptNonce: String? = nil,
        cacheScope: String? = nil,
        prefixCacheProtocol: Int? = nil,
        cacheReceiptBoundaryMode: String? = nil,
        cacheRepeatedPrefixTokens: Int? = nil,
        toolSchemaMetadataProtocol: Int? = nil,
        gemmaPromptContract: Int? = nil
    ) {
        self.issuedAtMs = issuedAtMs
        self.requestId = requestId
        self.serviceReservationID = serviceReservationID
        self.model = model
        self.recipientPublicKey = recipientPublicKey
        self.sealedBodySha256 = sealedBodySha256
        self.firstContentBudgetMs = firstContentBudgetMs.flatMap { $0 > 0 ? $0 : nil }
        self.promptWork = promptWork
        self.cacheReceiptNonce = cacheReceiptNonce
        self.cacheScope = cacheScope.flatMap { $0.isEmpty ? nil : $0 }
        self.prefixCacheProtocol = prefixCacheProtocol
        self.cacheReceiptBoundaryMode = cacheReceiptBoundaryMode
        self.cacheRepeatedPrefixTokens = cacheRepeatedPrefixTokens
        self.toolSchemaMetadataProtocol = toolSchemaMetadataProtocol
        self.gemmaPromptContract = gemmaPromptContract.flatMap { $0 == 0 ? nil : $0 }
    }

    enum CodingKeys: String, CodingKey {
        case issuedAtMs = "issued_at_ms"
        case requestId = "request_id"
        case serviceReservationID = "service_reservation_id"
        case model
        case recipientPublicKey = "recipient_public_key"
        case sealedBodySha256 = "sealed_body_sha256"
        case firstContentBudgetMs = "first_content_budget_ms"
        case promptWork = "prompt_work"
        case cacheReceiptNonce = "cache_receipt_nonce"
        case cacheScope = "cache_scope"
        case prefixCacheProtocol = "prefix_cache_protocol"
        case cacheReceiptBoundaryMode = "cache_receipt_boundary_mode"
        case cacheRepeatedPrefixTokens = "cache_repeated_prefix_tokens"
        case toolSchemaMetadataProtocol = "tool_schema_metadata_protocol"
        case gemmaPromptContract = "gemma_prompt_contract"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        issuedAtMs = try c.decode(Int64.self, forKey: .issuedAtMs)
        requestId = try c.decode(String.self, forKey: .requestId)
        serviceReservationID = try c.decodeIfPresent(String.self, forKey: .serviceReservationID)
        model = try c.decode(String.self, forKey: .model)
        recipientPublicKey = try c.decode(String.self, forKey: .recipientPublicKey)
        sealedBodySha256 = try c.decode(String.self, forKey: .sealedBodySha256)
        firstContentBudgetMs = (try c.decodeIfPresent(Int64.self, forKey: .firstContentBudgetMs))
            .flatMap { $0 > 0 ? $0 : nil }
        // Lenient auxiliary decoding matching shared request-signing-vectors.json:
        // empty/malformed prompt_work (`{}`/`"x"`), empty cache_scope (`""`), and
        // zero/malformed gemma_prompt_contract (`0`/`"two"`) decode as absent (`nil`).
        promptWork = (try? c.decodeIfPresent(PromptWork.self, forKey: .promptWork)).flatMap { $0 }
        cacheReceiptNonce = try c.decodeIfPresent(String.self, forKey: .cacheReceiptNonce)
        cacheScope = (try? c.decodeIfPresent(String.self, forKey: .cacheScope))?
            .flatMap { $0.isEmpty ? nil : $0 }
        prefixCacheProtocol = try c.decodeIfPresent(Int.self, forKey: .prefixCacheProtocol)
        cacheReceiptBoundaryMode = try c.decodeIfPresent(String.self, forKey: .cacheReceiptBoundaryMode)
        cacheRepeatedPrefixTokens = try c.decodeIfPresent(Int.self, forKey: .cacheRepeatedPrefixTokens)
        toolSchemaMetadataProtocol = try c.decodeIfPresent(Int.self, forKey: .toolSchemaMetadataProtocol)
        gemmaPromptContract = (try? c.decodeIfPresent(Int.self, forKey: .gemmaPromptContract))?
            .flatMap { $0 == 0 ? nil : $0 }
    }
}

// MARK: - RFC 7515 / RFC 9864 Ed25519 Compact JWS Verifier

/// Canonical `darkbloom-platform` request-signature JWS verifier
/// (`typ: "darkbloom-inference-request+jws"`, `alg: "Ed25519"`, RFC 7638 `kid`).
///
/// Matches all 38 shared `request-signing-vectors.json` vectors byte for byte:
/// 1. Strict 3-segment unpadded base64url compact JWS (`header.payload.sig`).
/// 2. Byte-for-byte protected header match for a pinned RFC 7638 `kid`
///    (rejects polymorphic `EdDSA`, `crit`, `jwk`, wrong `typ`, member reorder).
/// 3. Key expiry check (`nowMs < expiresAtMs` when expiry is set).
/// 4. Strict canonical base64url decoding (rejects non-zero trailing bits) +
///    64-byte Ed25519 signature verification (canonical scalar `S < L`) over
///    ASCII `"<header>.<payload>"` BEFORE decoding payload or running ECDH.
/// 5. Decode `SignedInferenceRequest`, enforce strict freshness
///    (`abs(nowMs - issuedAtMs) < freshnessMs`), verify bindings & outer-field
///    consistency (`first_content_budget_ms`, `prompt_work`, `service_reservation_id`,
///    cache fields, etc.), and enforce replay protection on `SHA256(header.payload)`.
public enum SovereignRequestJWS: Sendable {
    public static let jwsType = "darkbloom-inference-request+jws"
    public static let algorithm = "Ed25519"
    public static let keyIDLength = 43

    public static func protectedHeader(kid: String) -> String {
        #"{"alg":"\#(algorithm)","kid":"\#(kid)","typ":"\#(jwsType)"}"#
    }

    /// RFC 7638 JWK SHA-256 thumbprint (`kid`, 43-char unpadded base64url):
    /// `base64urlNoPad(SHA256({"crv":"Ed25519","kty":"OKP","x":"<base64urlNoPad(raw32)>"}))`
    public static func keyID(of publicKey: Curve25519.Signing.PublicKey) -> String {
        let jwk = #"{"crv":"Ed25519","kty":"OKP","x":"\#(base64URLNoPad(publicKey.rawRepresentation))"}"#
        return base64URLNoPad(Data(SHA256.hash(data: Data(jwk.utf8))))
    }

    public static func sign(
        _ payload: SignedInferenceRequest,
        using privateKey: Curve25519.Signing.PrivateKey
    ) throws -> String {
        let kid = keyID(of: privateKey.publicKey)
        let headerB64 = base64URLNoPad(Data(protectedHeader(kid: kid).utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payloadB64 = base64URLNoPad(try encoder.encode(payload))
        let signingInput = "\(headerB64).\(payloadB64)"
        let signature = try withDataIndependentTiming {
            try privateKey.signature(for: Data(signingInput.utf8))
        }
        return "\(signingInput).\(base64URLNoPad(signature))"
    }

    public static func verify(
        _ jws: String,
        request: CoordinatorMessage.InferenceRequest,
        pinnedKeys: [Curve25519.Signing.PublicKey],
        keyExpiries: [String: Int64] = [:],
        senderPublicKey: Data,
        ciphertext: Data,
        recipientPublicKey: Data?,
        freshness: TimeInterval,
        now: Date,
        served: inout CoordinatorServedRequests
    ) -> Result<SignedInferenceRequest, CoordinatorRequestVerifier.Refusal> {
        guard !pinnedKeys.isEmpty else { return .failure(.unknownKey) }
        guard let recipientPublicKey, recipientPublicKey.count == 32 else {
            return .failure(.badSignature)
        }

        // 1. Strict 3-segment unpadded base64url compact JWS split.
        let segments = jws.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3,
              segments.allSatisfy({ !$0.isEmpty && isUnpaddedBase64URL($0) })
        else {
            return .failure(.badSignature)
        }
        let headerSegment = segments[0]
        let payloadSegment = segments[1]
        let signatureSegment = segments[2]

        // 2. Byte-for-byte protected header match for a pinned RFC 7638 `kid`.
        guard let matched = pinnedKeys.compactMap({ key -> (Curve25519.Signing.PublicKey, String)? in
            let kid = keyID(of: key)
            let expectedHeader = base64URLNoPad(Data(protectedHeader(kid: kid).utf8))
            return expectedHeader == headerSegment ? (key, kid) : nil
        }).first else {
            return .failure(.unknownKey)
        }
        let (matchedKey, matchedKid) = matched

        // 3. Pin expiry check (`nowMs < expiresAtMs`).
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        if let expiryMs = keyExpiries[matchedKid], nowMs >= expiryMs {
            return .failure(.expiredKey)
        }

        // 4. Verify 64-byte Ed25519 signature (strict canonical base64url + S < L) BEFORE decoding payload or ECDH.
        let signingInput = Data(jws.utf8.prefix(headerSegment.utf8.count + 1 + payloadSegment.utf8.count))
        guard let signature = decodeBase64URLNoPadStrict(signatureSegment),
              signature.count == 64,
              isCanonicalEd25519Scalar(signature.suffix(32)),
              matchedKey.isValidSignature(signature, for: signingInput)
        else {
            return .failure(.badSignature)
        }

        // 5. Decode payload JSON (strict base64url + lenient auxiliary fields).
        guard let payloadData = decodeBase64URLNoPadStrict(payloadSegment),
              let payload = try? JSONDecoder().decode(SignedInferenceRequest.self, from: payloadData)
        else {
            return .failure(.badSignature)
        }

        // 6. Strict freshness inequality: strictly inside `freshnessMs` either way (`<`, not `<=`).
        let freshnessMs = Int64((freshness * 1000).rounded())
        guard nowMs - payload.issuedAtMs < freshnessMs,
              payload.issuedAtMs - nowMs < freshnessMs
        else {
            return .failure(.stale)
        }

        // 7. Required bindings: request_id, model, 32-byte recipient_public_key, 32-byte sealed_body_sha256.
        guard !payload.requestId.isEmpty,
              payload.requestId == request.requestId,
              !payload.model.isEmpty,
              let decodedRecipient = Data(base64Encoded: payload.recipientPublicKey),
              decodedRecipient.count == 32,
              decodedRecipient == recipientPublicKey,
              let decodedBodyDigest = Data(base64Encoded: payload.sealedBodySha256),
              decodedBodyDigest.count == 32
        else {
            return .failure(.badSignature)
        }
        let expectedSealedDigest = CoordinatorRequestSignature.sealedBodyDigest(
            senderPublicKey: senderPublicKey,
            ciphertext: ciphertext
        )
        guard decodedBodyDigest == expectedSealedDigest else {
            return .failure(.badSignature)
        }

        // 8. Verify ALL acted-on outer fields match the verified payload (blocking outer-field smuggling).
        guard optionalStringMatches(payload.serviceReservationID, request.serviceReservationID),
              optionalPositiveInt64Matches(payload.firstContentBudgetMs, request.firstContentBudgetMs),
              payload.promptWork == request.promptWork,
              optionalStringMatches(payload.cacheScope, request.cacheScope),
              optionalStringMatches(payload.cacheReceiptNonce, request.cacheReceiptNonce),
              optionalStringMatches(payload.cacheReceiptBoundaryMode, request.cacheReceiptBoundaryMode),
              optionalZeroIntMatches(payload.prefixCacheProtocol, request.prefixCacheProtocol),
              optionalZeroIntMatches(payload.toolSchemaMetadataProtocol, request.toolSchemaMetadataProtocol),
              optionalZeroIntMatches(payload.gemmaPromptContract, request.gemmaPromptContract),
              payload.cacheRepeatedPrefixTokens == request.cacheRepeatedPrefixTokens
        else {
            return .failure(.badSignature)
        }

        // 9. Replay protection keyed by SHA256("<headerB64>.<payloadB64>").
        let issuedAt = Date(timeIntervalSince1970: TimeInterval(payload.issuedAtMs) / 1000)
        let signingInputDigest = Data(SHA256.hash(data: signingInput))
        guard served.admit(signingInputDigest, until: issuedAt.addingTimeInterval(freshness), now: now) else {
            return .failure(.alreadyServed)
        }

        return .success(payload)
    }

    // MARK: - Helpers

    private static func optionalStringMatches(_ lhs: String?, _ rhs: String?) -> Bool {
        (lhs ?? "") == (rhs ?? "")
    }

    private static func optionalZeroIntMatches(_ lhs: Int?, _ rhs: Int?) -> Bool {
        let a = (lhs ?? 0) == 0 ? 0 : (lhs ?? 0)
        let b = (rhs ?? 0) == 0 ? 0 : (rhs ?? 0)
        return a == b
    }

    private static func optionalPositiveInt64Matches(_ lhs: Int64?, _ rhs: Int64?) -> Bool {
        let a = (lhs ?? 0) > 0 ? lhs : nil
        let b = (rhs ?? 0) > 0 ? rhs : nil
        return a == b
    }

    /// Ed25519 group order L, little-endian (RFC 8032 section 5.1).
    private static let ed25519GroupOrder: [UInt8] = [
        0xED, 0xD3, 0xF5, 0x5C, 0x1A, 0x63, 0x12, 0x58, 0xD6, 0x9C, 0xF7, 0xA2, 0xDE, 0xF9, 0xDE, 0x14,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
    ]

    /// RFC 8032 §5.1.7 canonical scalar check (`S < L`).
    static func isCanonicalEd25519Scalar(_ scalar: Data) -> Bool {
        let bytes = [UInt8](scalar)
        guard bytes.count == 32 else { return false }
        for index in stride(from: 31, through: 0, by: -1) where bytes[index] != ed25519GroupOrder[index] {
            return bytes[index] < ed25519GroupOrder[index]
        }
        return false
    }

    public static func base64URLNoPad(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func isUnpaddedBase64URL(_ segment: Substring) -> Bool {
        segment.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"),
                 UInt8(ascii: "_"):
                return true
            default:
                return false
            }
        }
    }

    /// Strict canonical unpadded base64url decoder: rejects non-zero trailing
    /// padding bits (matching Go `base64.RawURLEncoding.Strict()`).
    static func decodeBase64URLNoPadStrict(_ segment: Substring) -> Data? {
        var text = segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        switch text.count % 4 {
        case 0: break
        case 2: text += "=="
        case 3: text += "="
        default: return nil
        }
        guard let decoded = Data(base64Encoded: text) else { return nil }
        // Re-encode check rejects any non-canonical non-zero trailing bits.
        guard base64URLNoPad(decoded) == segment else { return nil }
        return decoded
    }
}
