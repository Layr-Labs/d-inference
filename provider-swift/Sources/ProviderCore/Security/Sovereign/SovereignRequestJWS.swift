#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - register.request_signing

/// `register.request_signing`: advertises this build's pinned coordinator
/// request-signing Ed25519 keys (RFC 7638 JWK thumbprints) so `darkbloom-platform`
/// signs `inference_request` frames with a `signed_request` JWS the provider accepts.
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
    /// pinned Ed25519 keys, or returns `nil` when no keys are pinned so builds
    /// without pins keep their registration frame unchanged.
    public static func from(
        verifier: CoordinatorRequestVerifier,
        requireSignature: Bool = false
    ) -> ProviderRequestSigning? {
        guard !verifier.keys.isEmpty else { return nil }
        let pins = verifier.keys.values
            .map { Pin(keyID: SovereignRequestJWS.keyID(of: $0)) }
            .sorted { $0.keyID < $1.keyID }
        return ProviderRequestSigning(
            keys: Array(pins.prefix(8)),
            requireSignature: requireSignature ? true : nil,
            clockSkewMs: nil
        )
    }
}

// MARK: - SignedInferenceRequest (JWS Payload)

/// Payload of `inference_request.signed_request` compact Ed25519 JWS.
/// Matches `SignedInferenceRequest` in `darkbloom-platform/coordinator/protocol/request_signing.go`
/// field for field.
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
        self.firstContentBudgetMs = firstContentBudgetMs
        self.promptWork = promptWork
        self.cacheReceiptNonce = cacheReceiptNonce
        self.cacheScope = cacheScope
        self.prefixCacheProtocol = prefixCacheProtocol
        self.cacheReceiptBoundaryMode = cacheReceiptBoundaryMode
        self.cacheRepeatedPrefixTokens = cacheRepeatedPrefixTokens
        self.toolSchemaMetadataProtocol = toolSchemaMetadataProtocol
        self.gemmaPromptContract = gemmaPromptContract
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
}

// MARK: - RFC 7515 / RFC 9864 Ed25519 Compact JWS Verifier

/// Canonical `darkbloom-platform` request-signature JWS verifier
/// (`typ: "darkbloom-inference-request+jws"`, `alg: "Ed25519"`, RFC 7638 `kid`).
///
/// Verification runs STRICTLY BEFORE payload decoding and BEFORE any X25519
/// private-key ECDH operation:
/// 1. Split into 3 non-empty unpadded base64url segments (`header.payload.sig`).
/// 2. Match `header` byte-for-byte against `base64url({"alg":"Ed25519","kid":"<kid>","typ":"darkbloom-inference-request+jws"})`
///    for a pinned key `kid` (rejects polymorphic `EdDSA` and unknown/extra header keys).
/// 3. Verify 64-byte Ed25519 signature (including RFC 8032 §5.1.7 canonical scalar `S < L`)
///    over ASCII `"<header>.<payload>"`.
/// 4. Decode `SignedInferenceRequest` JSON payload and verify freshness,
///    `request_id`, `recipient_public_key`, `sealed_body_sha256`, outer-field
///    consistency, and replay protection (`CoordinatorServedRequests`).
public enum SovereignRequestJWS: Sendable {
    public static let jwsType = "darkbloom-inference-request+jws"
    public static let algorithm = "Ed25519"
    public static let keyIDLength = 43

    /// Protected header string byte-for-byte identical to Go `RequestSigningHeader(kid)`.
    public static func protectedHeader(kid: String) -> String {
        #"{"alg":"\#(algorithm)","kid":"\#(kid)","typ":"\#(jwsType)"}"#
    }

    /// RFC 7638 JWK SHA-256 thumbprint (`kid`, 43-char unpadded base64url):
    /// `base64urlNoPad(SHA256({"crv":"Ed25519","kty":"OKP","x":"<base64urlNoPad(raw32)>"}))`
    public static func keyID(of publicKey: Curve25519.Signing.PublicKey) -> String {
        let jwk = #"{"crv":"Ed25519","kty":"OKP","x":"\#(base64URLNoPad(publicKey.rawRepresentation))"}"#
        return base64URLNoPad(Data(SHA256.hash(data: Data(jwk.utf8))))
    }

    /// Signs a `SignedInferenceRequest` into a compact RFC 7515 / RFC 9864 JWS
    /// string (used by tests and golden vector verification).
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

    /// Verifies `jws` against `pinnedKeys` and `request` outer fields, recording
    /// `SHA256("<headerB64>.<payloadB64>")` in `served` for replay protection.
    ///
    /// Returns `nil` + decoded `SignedInferenceRequest` on success, or a
    /// `CoordinatorRequestVerifier.Refusal` on any verification failure.
    public static func verify(
        _ jws: String,
        request: CoordinatorMessage.InferenceRequest,
        pinnedKeys: [Curve25519.Signing.PublicKey],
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
        guard let matchedKey = pinnedKeys.first(where: { key in
            let expectedHeader = base64URLNoPad(Data(protectedHeader(kid: keyID(of: key)).utf8))
            return expectedHeader == headerSegment
        }) else {
            return .failure(.unknownKey)
        }

        // 3. Verify 64-byte Ed25519 signature (canonical S < L) BEFORE decoding payload or ECDH.
        let signingInput = Data(jws.utf8.prefix(headerSegment.utf8.count + 1 + payloadSegment.utf8.count))
        guard let signature = decodeBase64URLNoPad(signatureSegment),
              signature.count == 64,
              isCanonicalEd25519Scalar(signature.suffix(32)),
              matchedKey.isValidSignature(signature, for: signingInput)
        else {
            return .failure(.badSignature)
        }

        // 4. Decode payload JSON and validate bindings + freshness + outer-field parity.
        guard let payloadData = decodeBase64URLNoPad(payloadSegment),
              let payload = try? JSONDecoder().decode(SignedInferenceRequest.self, from: payloadData)
        else {
            return .failure(.badSignature)
        }

        let issuedAt = Date(timeIntervalSince1970: TimeInterval(payload.issuedAtMs) / 1000)
        guard abs(issuedAt.timeIntervalSince(now)) <= freshness else {
            return .failure(.stale)
        }

        guard payload.requestId == request.requestId else {
            return .failure(.badSignature)
        }
        guard payload.recipientPublicKey == recipientPublicKey.base64EncodedString() else {
            return .failure(.badSignature)
        }
        let expectedSealedDigest = CoordinatorRequestSignature.sealedBodyDigest(
            senderPublicKey: senderPublicKey,
            ciphertext: ciphertext
        ).base64EncodedString()
        guard payload.sealedBodySha256 == expectedSealedDigest else {
            return .failure(.badSignature)
        }

        // Verify every outer field matches the signed payload (respecting Go omitempty).
        guard optionalStringMatches(payload.serviceReservationID, request.serviceReservationID),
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

        // 5. Replay protection keyed by SHA256("<headerB64>.<payloadB64>").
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

    private static func decodeBase64URLNoPad(_ segment: Substring) -> Data? {
        var text = segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        switch text.count % 4 {
        case 0: break
        case 2: text += "=="
        case 3: text += "="
        default: return nil
        }
        return Data(base64Encoded: text)
    }
}
