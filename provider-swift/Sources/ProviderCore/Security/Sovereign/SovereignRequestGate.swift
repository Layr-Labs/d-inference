#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Audit phase emitted by `SovereignRequestGate` so tests and diagnostics can
/// verify strict cryptographic ordering (JWS verification BEFORE any X25519
/// private-key ECDH operation).
public enum SovereignRequestGatePhase: String, Sendable, Equatable {
    case policyCheckStarted = "policy_check_started"
    case jwsVerifyStarted = "jws_verify_started"
    case jwsVerifySucceeded = "jws_verify_succeeded"
    case jwsVerifyRejected = "jws_verify_rejected"
    case ecdhDecryptStarted = "ecdh_decrypt_started"
    case ecdhDecryptSucceeded = "ecdh_decrypt_succeeded"
    case ecdhDecryptFailed = "ecdh_decrypt_failed"
}

public enum SovereignRequestGateError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case signatureEnforcementDisabled
    case sealedCacheMetadataNotOnly(SealedCacheMetadataMode)
    case cleartextCacheScopeForbidden
    case invalidSenderPublicKeyLength(Int)
    case missingRecipientPublicKey
    case signatureRefused(CoordinatorRequestVerifier.Refusal)
    case decryptionFailed

    public var description: String {
        switch self {
        case .signatureEnforcementDisabled:
            return "sovereign request gate: coordinator Ed25519 signature enforcement must be enabled with >= 1 pinned key"
        case .sealedCacheMetadataNotOnly(let mode):
            return "sovereign request gate: SealedCacheMetadata must be 'only' (got '\(mode.rawValue)')"
        case .cleartextCacheScopeForbidden:
            return "sovereign request gate: cleartext cache_scope on outer frame is forbidden in Sovereign Serving Mode"
        case .invalidSenderPublicKeyLength(let length):
            return "sovereign request gate: expected 32-byte sender X25519 public key, got \(length)"
        case .missingRecipientPublicKey:
            return "sovereign request gate: missing 32-byte recipient X25519 public key"
        case .signatureRefused(let refusal):
            return "sovereign request gate: coordinator signature refused (\(refusal.rawValue)) before ECDH"
        case .decryptionFailed:
            return "sovereign request gate: X25519 NaCl-box decryption failed after JWS verification"
        }
    }

    public var errorDescription: String? { description }
}

/// Witness token proving a coordinator `InferenceRequest` passed Ed25519 JWS
/// verification, freshness, replay protection, and `SealedCacheMetadata = "only"`
/// enforcement BEFORE any `NodeKeyPair` X25519 private-key ECDH operation.
public struct SovereignVerifiedRequest: Sendable {
    public let requestId: String
    public let senderPublicKey: Data
    public let ciphertext: Data

    fileprivate init(requestId: String, senderPublicKey: Data, ciphertext: Data) {
        self.requestId = requestId
        self.senderPublicKey = senderPublicKey
        self.ciphertext = ciphertext
    }
}

/// Fail-closed Sovereign Serving Mode request gate (ZTEP v0).
///
/// Enforces two critical invariants that eliminate both the chosen-input GoFetch
/// X25519 oracle and the forged-frame prefix-cache oracle:
/// 1. `SealedCacheMetadata` MUST be `.only`, and any outer-frame cleartext
///    `cache_scope` is rejected immediately.
/// 2. Coordinator Ed25519 JWS verification (`CoordinatorRequestVerifier`, with
///    `requireSignature == true` and non-empty pinned keys) executes inside
///    `withDataIndependentTiming` **strictly BEFORE** any `NodeKeyPair` X25519
///    private-key ECDH operation. An unsigned, forged, stale, or replayed frame
///    never touches the X25519 private key.
public struct SovereignRequestGate: Sendable {
    public let verifier: CoordinatorRequestVerifier
    public let sealedCacheMetadataMode: SealedCacheMetadataMode

    public init(
        verifier: CoordinatorRequestVerifier,
        sealedCacheMetadataMode: SealedCacheMetadataMode = .only
    ) throws {
        guard verifier.requireSignature && !verifier.keys.isEmpty else {
            throw SovereignRequestGateError.signatureEnforcementDisabled
        }
        guard sealedCacheMetadataMode == .only else {
            throw SovereignRequestGateError.sealedCacheMetadataNotOnly(sealedCacheMetadataMode)
        }
        self.verifier = verifier
        self.sealedCacheMetadataMode = sealedCacheMetadataMode
    }

    /// Verifies `SealedCacheMetadata="only"` and coordinator Ed25519 JWS
    /// signature strictly before returning a `SovereignVerifiedRequest` witness.
    public func verifyBeforeECDH(
        _ request: CoordinatorMessage.InferenceRequest,
        senderPublicKey: Data,
        ciphertext: Data,
        recipientPublicKey: Data,
        now: Date = Date(),
        served: inout CoordinatorServedRequests,
        onPhase: ((SovereignRequestGatePhase) -> Void)? = nil
    ) throws -> SovereignVerifiedRequest {
        onPhase?(.policyCheckStarted)

        guard sealedCacheMetadataMode == .only else {
            throw SovereignRequestGateError.sealedCacheMetadataNotOnly(sealedCacheMetadataMode)
        }
        if let scope = request.cacheScope, !scope.isEmpty {
            throw SovereignRequestGateError.cleartextCacheScopeForbidden
        }
        guard senderPublicKey.count == 32 else {
            throw SovereignRequestGateError.invalidSenderPublicKeyLength(senderPublicKey.count)
        }
        guard recipientPublicKey.count == 32 else {
            throw SovereignRequestGateError.missingRecipientPublicKey
        }

        onPhase?(.jwsVerifyStarted)
        // Ed25519 signature verification uses only public data; PSTATE.DIT is
        // reserved for secret-key operations (X25519 ECDH / AES-GCM / secretbox).
        //
        // Supports canonical `darkbloom-platform` `signed_request` compact Ed25519
        // JWS (`darkbloom-inference-request+jws`) first (failing closed on any
        // error), falling back to legacy `coordinator_signature` only when
        // `signed_request` is absent. In sovereign strict mode, also verifies that
        // `SignedInferenceRequest.cache_scope` is absent/empty!
        if let signedJWS = request.signedRequest, !signedJWS.isEmpty {
            switch SovereignRequestJWS.verify(
                signedJWS,
                request: request,
                pinnedKeys: Array(verifier.keys.values),
                senderPublicKey: senderPublicKey,
                ciphertext: ciphertext,
                recipientPublicKey: recipientPublicKey,
                freshness: verifier.freshness,
                now: now,
                served: &served
            ) {
            case .success(let payload):
                if let signedScope = payload.cacheScope, !signedScope.isEmpty {
                    onPhase?(.jwsVerifyRejected)
                    throw SovereignRequestGateError.cleartextCacheScopeForbidden
                }
            case .failure(let refusal):
                onPhase?(.jwsVerifyRejected)
                throw SovereignRequestGateError.signatureRefused(refusal)
            }
        } else {
            let refusal = verifier.check(
                request,
                senderPublicKey: senderPublicKey,
                ciphertext: ciphertext,
                recipientPublicKey: recipientPublicKey,
                now: now,
                served: &served
            )
            if let refusal {
                onPhase?(.jwsVerifyRejected)
                throw SovereignRequestGateError.signatureRefused(refusal)
            }
        }
        onPhase?(.jwsVerifySucceeded)

        return SovereignVerifiedRequest(
            requestId: request.requestId,
            senderPublicKey: senderPublicKey,
            ciphertext: ciphertext
        )
    }

    /// Atomically verifies the coordinator Ed25519 JWS signature BEFORE invoking
    /// `NodeKeyPair` X25519 private-key decryption inside `withDataIndependentTiming`.
    public func verifyAndDecrypt(
        _ request: CoordinatorMessage.InferenceRequest,
        senderPublicKey: Data,
        ciphertext: Data,
        using keyPair: NodeKeyPair,
        now: Date = Date(),
        served: inout CoordinatorServedRequests,
        onPhase: ((SovereignRequestGatePhase) -> Void)? = nil,
        ecdhDecrypt: ((SovereignVerifiedRequest, NodeKeyPair) throws -> Data)? = nil
    ) throws -> Data {
        let verified = try verifyBeforeECDH(
            request,
            senderPublicKey: senderPublicKey,
            ciphertext: ciphertext,
            recipientPublicKey: keyPair.publicKeyBytes,
            now: now,
            served: &served,
            onPhase: onPhase
        )

        onPhase?(.ecdhDecryptStarted)
        do {
            let plaintext = try withDataIndependentTiming {
                if let custom = ecdhDecrypt {
                    return try custom(verified, keyPair)
                }
                return try keyPair.decrypt(
                    senderPublicKey: verified.senderPublicKey,
                    ciphertext: verified.ciphertext
                )
            }
            onPhase?(.ecdhDecryptSucceeded)
            return plaintext
        } catch {
            onPhase?(.ecdhDecryptFailed)
            throw SovereignRequestGateError.decryptionFailed
        }
    }
}
