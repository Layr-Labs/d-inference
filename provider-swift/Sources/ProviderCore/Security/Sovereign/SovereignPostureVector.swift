#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Provenance source of the reported OS build (`os_build` / `TCBUpToDate`).
///
/// **Honesty invariant:** Apple App Attest on macOS 27 hardware-attests SIP +
/// Full Security (`mac_acl` `rsec=1`) and `Darkbloom.app` CDHash, **NOT** the
/// macOS build number. On consumer Macs, reading `kern.osversion` locally MUST
/// ALWAYS be labeled `"provider_asserted"`. Only Apple Managed Device
/// Attestation (MDA, OID `.8.10.1`/`.8.10.2`/`.8.10.3`) attests OS, sepOS, and
/// LLB versions from outside XNU (`"mda_attested"`).
public enum TCBUpToDateSource: String, Codable, Sendable, Equatable {
    case providerAsserted = "provider_asserted"
    case mdaAttested = "mda_attested"
    case unknown
}

/// Wire-serializable ZTEP v0 Sovereign Serving Mode posture vector reported at
/// registration and reflected in `darkbloom-platform`'s `aci/1` coordinator
/// admission schema.
public struct SovereignPostureVector: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var tier: String

    // Process & Metal capture hardening
    public var environmentScrubbedPreMetal: Bool
    public var metalDeviceClass: String
    public var metalCaptureBlocked: Bool
    public var inheritedExceptionPortsCleared: Bool
    public var ptDenyAttachEnabled: Bool
    public var rlimitCoreZero: Bool
    public var crashSignalsSuppressed: Bool

    // Network, JWS-before-ECDH, GoFetch DIT, and cache metadata sealing
    public var tlsSpkiPinFailClosed: Bool
    public var coordinatorJwsRequired: Bool
    public var jwsVerifiedBeforeEcdh: Bool
    public var ditGuardEnabled: Bool
    public var sealedCacheMetadataMode: String
    public var prefixCacheMode: String
    public var idleKvEncryptionEnabled: Bool
    public var gpuKvZeroOnRelease: Bool

    // Authenticated non-mmap weight vault
    public var weightVaultVerifiedAnonymous: Bool
    public var fileBackedMmapForbidden: Bool
    public var modelWeightsProvenance: String

    // Whisper Leak framing & usage suppression
    public var whisperLeakPaddingBucketBytes: Int
    public var whisperLeakTickCoalescingMs: Int
    public var cleartextUsageSuppressed: Bool
    public var localUsageHistorySuppressed: Bool

    // Hardware & OS posture (honest claim hygiene)
    public var siliconGeneration: String
    public var siliconTierEligible: Bool
    public var featDitSupported: Bool
    public var mieHardwareSupported: Bool
    public var sipEnabled: Bool
    public var secureBootFull: Bool
    public var hardenedRuntimeEnabled: Bool
    public var osBuild: String?
    public var tcbUpToDateSource: TCBUpToDateSource
    /// Always `"unknown"` on consumer Apple Silicon Macs (no hardware DRAM/GPU TEE).
    public var teeAttested: String
    /// Always `"unknown"` on consumer Apple Silicon Macs (no confidential GPU TEE).
    public var gpuAttested: String
    public var capturedAtUnixMs: Int64

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tier
        case environmentScrubbedPreMetal = "environment_scrubbed_pre_metal"
        case metalDeviceClass = "metal_device_class"
        case metalCaptureBlocked = "metal_capture_blocked"
        case inheritedExceptionPortsCleared = "inherited_exception_ports_cleared"
        case ptDenyAttachEnabled = "pt_deny_attach_enabled"
        case rlimitCoreZero = "rlimit_core_zero"
        case crashSignalsSuppressed = "crash_signals_suppressed"
        case tlsSpkiPinFailClosed = "tls_spki_pin_fail_closed"
        case coordinatorJwsRequired = "coordinator_jws_required"
        case jwsVerifiedBeforeEcdh = "jws_verified_before_ecdh"
        case ditGuardEnabled = "dit_guard_enabled"
        case sealedCacheMetadataMode = "sealed_cache_metadata_mode"
        case prefixCacheMode = "prefix_cache_mode"
        case idleKvEncryptionEnabled = "idle_kv_encryption_enabled"
        case gpuKvZeroOnRelease = "gpu_kv_zero_on_release"
        case weightVaultVerifiedAnonymous = "weight_vault_verified_anonymous"
        case fileBackedMmapForbidden = "file_backed_mmap_forbidden"
        case modelWeightsProvenance = "model_weights_provenance"
        case whisperLeakPaddingBucketBytes = "whisper_leak_padding_bucket_bytes"
        case whisperLeakTickCoalescingMs = "whisper_leak_tick_coalescing_ms"
        case cleartextUsageSuppressed = "cleartext_usage_suppressed"
        case localUsageHistorySuppressed = "local_usage_history_suppressed"
        case siliconGeneration = "silicon_generation"
        case siliconTierEligible = "silicon_tier_eligible"
        case featDitSupported = "feat_dit_supported"
        case mieHardwareSupported = "mie_hardware_supported"
        case sipEnabled = "sip_enabled"
        case secureBootFull = "secure_boot_full"
        case hardenedRuntimeEnabled = "hardened_runtime_enabled"
        case osBuild = "os_build"
        case tcbUpToDateSource = "tcb_up_to_date_source"
        case teeAttested = "tee_attested"
        case gpuAttested = "gpu_attested"
        case capturedAtUnixMs = "captured_at_unix_ms"
    }

    public init(
        schemaVersion: Int = currentSchemaVersion,
        tier: String = "sovereign",
        environmentScrubbedPreMetal: Bool,
        metalDeviceClass: String,
        metalCaptureBlocked: Bool,
        inheritedExceptionPortsCleared: Bool,
        ptDenyAttachEnabled: Bool,
        rlimitCoreZero: Bool,
        crashSignalsSuppressed: Bool,
        tlsSpkiPinFailClosed: Bool,
        coordinatorJwsRequired: Bool,
        jwsVerifiedBeforeEcdh: Bool,
        ditGuardEnabled: Bool,
        sealedCacheMetadataMode: String,
        prefixCacheMode: String,
        idleKvEncryptionEnabled: Bool,
        gpuKvZeroOnRelease: Bool,
        weightVaultVerifiedAnonymous: Bool,
        fileBackedMmapForbidden: Bool,
        modelWeightsProvenance: String,
        whisperLeakPaddingBucketBytes: Int,
        whisperLeakTickCoalescingMs: Int,
        cleartextUsageSuppressed: Bool,
        localUsageHistorySuppressed: Bool,
        siliconGeneration: String,
        siliconTierEligible: Bool,
        featDitSupported: Bool,
        mieHardwareSupported: Bool,
        sipEnabled: Bool,
        secureBootFull: Bool,
        hardenedRuntimeEnabled: Bool,
        osBuild: String?,
        tcbUpToDateSource: TCBUpToDateSource,
        teeAttested: String = "unknown",
        gpuAttested: String = "unknown",
        capturedAtUnixMs: Int64
    ) {
        self.schemaVersion = schemaVersion
        self.tier = tier
        self.environmentScrubbedPreMetal = environmentScrubbedPreMetal
        self.metalDeviceClass = metalDeviceClass
        self.metalCaptureBlocked = metalCaptureBlocked
        self.inheritedExceptionPortsCleared = inheritedExceptionPortsCleared
        self.ptDenyAttachEnabled = ptDenyAttachEnabled
        self.rlimitCoreZero = rlimitCoreZero
        self.crashSignalsSuppressed = crashSignalsSuppressed
        self.tlsSpkiPinFailClosed = tlsSpkiPinFailClosed
        self.coordinatorJwsRequired = coordinatorJwsRequired
        self.jwsVerifiedBeforeEcdh = jwsVerifiedBeforeEcdh
        self.ditGuardEnabled = ditGuardEnabled
        self.sealedCacheMetadataMode = sealedCacheMetadataMode
        self.prefixCacheMode = prefixCacheMode
        self.idleKvEncryptionEnabled = idleKvEncryptionEnabled
        self.gpuKvZeroOnRelease = gpuKvZeroOnRelease
        self.weightVaultVerifiedAnonymous = weightVaultVerifiedAnonymous
        self.fileBackedMmapForbidden = fileBackedMmapForbidden
        self.modelWeightsProvenance = modelWeightsProvenance
        self.whisperLeakPaddingBucketBytes = whisperLeakPaddingBucketBytes
        self.whisperLeakTickCoalescingMs = whisperLeakTickCoalescingMs
        self.cleartextUsageSuppressed = cleartextUsageSuppressed
        self.localUsageHistorySuppressed = localUsageHistorySuppressed
        self.siliconGeneration = siliconGeneration
        self.siliconTierEligible = siliconTierEligible
        self.featDitSupported = featDitSupported
        self.mieHardwareSupported = mieHardwareSupported
        self.sipEnabled = sipEnabled
        self.secureBootFull = secureBootFull
        self.hardenedRuntimeEnabled = hardenedRuntimeEnabled
        self.osBuild = osBuild
        self.tcbUpToDateSource = tcbUpToDateSource
        self.teeAttested = teeAttested
        self.gpuAttested = gpuAttested
        self.capturedAtUnixMs = capturedAtUnixMs
    }

    /// Constructs a wire-serializable `SovereignPostureVector` from a verified
    /// `SovereignServingPolicy`. On consumer Macs (where `isMDAAttested == false`),
    /// any locally read `osBuild` (`kern.osversion`) is ALWAYS labeled
    /// `tcbUpToDateSource = .providerAsserted` (or `.unknown` if nil).
    public static func from(
        policy: SovereignServingPolicy,
        weightsVerified: Bool,
        osBuild: String? = AppleSiliconFloorEvaluator.localOSBuild(),
        isMDAAttested: Bool = false,
        capturedAt: Date = Date()
    ) -> SovereignPostureVector {
        let tcbSource: TCBUpToDateSource
        if osBuild == nil || osBuild?.isEmpty == true {
            tcbSource = .unknown
        } else if isMDAAttested {
            tcbSource = .mdaAttested
        } else {
            // Consumer Mac: local `kern.osversion` read is NEVER hardware-attested
            // by App Attest; label honestly as `provider_asserted`.
            tcbSource = .providerAsserted
        }

        let metalVerified: Bool
        let deviceClass: String
        if let dev = policy.metalDevice,
           (try? MetalCaptureGuard.evaluate(
               deviceName: dev.deviceName,
               deviceClassName: dev.deviceClassName,
               supportsGPUTraceDocument: dev.supportsGPUTraceDocument
           )) != nil
        {
            metalVerified = true
            deviceClass = dev.deviceClassName
        } else {
            metalVerified = false
            deviceClass = policy.metalDevice?.deviceClassName ?? "unavailable"
        }

        return SovereignPostureVector(
            schemaVersion: currentSchemaVersion,
            tier: "sovereign",
            environmentScrubbedPreMetal: policy.startupHardening.environmentScrubbed,
            metalDeviceClass: deviceClass,
            metalCaptureBlocked: metalVerified,
            inheritedExceptionPortsCleared: policy.startupHardening.isClean,
            ptDenyAttachEnabled: policy.startupHardening.antiDebugEnabled,
            rlimitCoreZero: policy.startupHardening.coreDumpsDisabled,
            crashSignalsSuppressed: policy.startupHardening.crashSignalsSuppressed,
            tlsSpkiPinFailClosed: policy.tlsServerPinMode == .failClosed,
            coordinatorJwsRequired: policy.requireCoordinatorSignature && policy.pinnedSigningKeyCount > 0,
            jwsVerifiedBeforeEcdh: policy.jwsVerifiedBeforeECDH,
            ditGuardEnabled: policy.ditGuardEnabled,
            sealedCacheMetadataMode: policy.sealedCacheMetadataMode.rawValue,
            prefixCacheMode: policy.prefixCacheMode.rawValue,
            idleKvEncryptionEnabled: policy.idleKVEncryptionEnabled,
            gpuKvZeroOnRelease: policy.gpuKVZeroOnRelease,
            weightVaultVerifiedAnonymous: policy.weightLoadingMode == .authenticatedAnonymousMemory && weightsVerified,
            fileBackedMmapForbidden: policy.fileBackedMMapForbidden,
            modelWeightsProvenance: (policy.weightLoadingMode == .authenticatedAnonymousMemory && weightsVerified)
                ? "verified" : "unknown",
            whisperLeakPaddingBucketBytes: policy.whisperLeakConfig.enabled
                ? policy.whisperLeakConfig.bucketSizeBytes : 0,
            whisperLeakTickCoalescingMs: (policy.whisperLeakConfig.enabled && policy.whisperLeakConfig.tickCoalescingEnabled)
                ? policy.whisperLeakConfig.tickIntervalMilliseconds : 0,
            cleartextUsageSuppressed: policy.suppressCleartextUsage,
            localUsageHistorySuppressed: policy.suppressLocalUsageHistory,
            siliconGeneration: policy.siliconAssessment.generation.wireName,
            siliconTierEligible: policy.siliconAssessment.isSovereignEligible,
            featDitSupported: policy.siliconAssessment.featDITSupported,
            mieHardwareSupported: policy.siliconAssessment.mieHardwareSupported,
            sipEnabled: policy.sipEnabled,
            secureBootFull: policy.secureBootFull,
            hardenedRuntimeEnabled: policy.hardenedRuntimeEnabled,
            osBuild: osBuild,
            tcbUpToDateSource: tcbSource,
            teeAttested: "unknown",
            gpuAttested: "unknown",
            capturedAtUnixMs: Int64(capturedAt.timeIntervalSince1970 * 1000)
        )
    }

    /// Deterministic sorted-keys UTF-8 JSON bytes covered by the posture signature.
    public func canonicalJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Coordinator-side mirror admission check: returns every unsatisfied ZTEP v0
    /// predicate on this wire vector (empty iff admissible for `tier: sovereign`).
    public func admissionViolations() -> [SovereignPolicyViolation] {
        var violations: [SovereignPolicyViolation] = []
        if !inheritedExceptionPortsCleared { violations.append(.inheritedExceptionPortsNotCleared) }
        if !environmentScrubbedPreMetal { violations.append(.environmentNotScrubbedPreMetal) }
        if !ptDenyAttachEnabled { violations.append(.ptDenyAttachNotActive) }
        if !rlimitCoreZero { violations.append(.rlimitCoreNotZero) }
        if !crashSignalsSuppressed { violations.append(.crashSignalsNotSuppressed) }
        if !metalCaptureBlocked
            || (try? MetalCaptureGuard.evaluate(
                deviceName: "",
                deviceClassName: metalDeviceClass,
                supportsGPUTraceDocument: !metalCaptureBlocked
            )) == nil
        {
            violations.append(.metalDeviceUnverifiedOrWrapped)
        }
        if !siliconTierEligible { violations.append(.siliconBelowM3Floor) }
        if !featDitSupported { violations.append(.featDitUnsupported) }
        if !tlsSpkiPinFailClosed { violations.append(.tlsPinNotFailClosed) }
        if !coordinatorJwsRequired { violations.append(.coordinatorSignatureNotRequired) }
        if !jwsVerifiedBeforeEcdh { violations.append(.jwsNotVerifiedBeforeEcdh) }
        if !ditGuardEnabled { violations.append(.ditGuardDisabled) }
        if sealedCacheMetadataMode != SealedCacheMetadataMode.only.rawValue {
            violations.append(.sealedCacheMetadataNotOnly)
        }
        if prefixCacheMode != SovereignPrefixCacheMode.memoryOnly.rawValue {
            violations.append(.prefixCacheNotMemoryOnly)
        }
        if !idleKvEncryptionEnabled { violations.append(.idleKvEncryptionDisabled) }
        if !gpuKvZeroOnRelease { violations.append(.gpuKvZeroOnReleaseDisabled) }
        if !weightVaultVerifiedAnonymous || modelWeightsProvenance != "verified" {
            violations.append(.weightVaultNotAuthenticatedAnonymous)
        }
        if !fileBackedMmapForbidden { violations.append(.fileBackedMmapNotForbidden) }
        if whisperLeakPaddingBucketBytes <= 0
            || (try? WhisperLeakPadder.validateBucketSize(whisperLeakPaddingBucketBytes)) == nil
        {
            violations.append(.whisperLeakPaddingDisabled)
        }
        if whisperLeakTickCoalescingMs <= 0 {
            violations.append(.whisperLeakTickCoalescingDisabled)
        }
        if !cleartextUsageSuppressed { violations.append(.cleartextUsageNotSuppressed) }
        if !localUsageHistorySuppressed { violations.append(.localUsageHistoryNotSuppressed) }
        if !sipEnabled { violations.append(.sipNotEnabled) }
        if !secureBootFull { violations.append(.secureBootNotFull) }
        if !hardenedRuntimeEnabled { violations.append(.hardenedRuntimeNotEnabled) }
        return violations
    }

    public var isAdmissibleForSovereignTier: Bool {
        admissionViolations().isEmpty
    }
}

/// Domain-separated signed envelope carrying a `SovereignPostureVector`.
public struct SignedSovereignPostureVector: Codable, Sendable, Equatable {
    public static let signatureDomain = "darkbloom-sovereign-posture-v1:"

    public let posture: SovereignPostureVector
    /// Lowercase hex SHA-256 of `posture.canonicalJSON()`.
    public let payloadSHA256: String
    /// `"ecdsa-p256-se"` (Secure Enclave) or `"ed25519"`.
    public let signatureAlgorithm: String
    /// Base64 public key corresponding to `signatureAlgorithm`.
    public let publicKey: String
    /// Base64 signature over `signatureDomain || canonicalJSON()`.
    public let signature: String

    enum CodingKeys: String, CodingKey {
        case posture
        case payloadSHA256 = "payload_sha256"
        case signatureAlgorithm = "signature_algorithm"
        case publicKey = "public_key"
        case signature
    }

    public init(
        posture: SovereignPostureVector,
        payloadSHA256: String,
        signatureAlgorithm: String,
        publicKey: String,
        signature: String
    ) {
        self.posture = posture
        self.payloadSHA256 = payloadSHA256
        self.signatureAlgorithm = signatureAlgorithm
        self.publicKey = publicKey
        self.signature = signature
    }

    /// Signs `posture` with a hardware Secure Enclave `AttestationSigner`.
    public static func sign(
        _ posture: SovereignPostureVector,
        using signer: any AttestationSigner
    ) throws -> SignedSovereignPostureVector {
        let canonical = try posture.canonicalJSON()
        let digest = Data(SHA256.hash(data: canonical)).map { String(format: "%02x", $0) }.joined()
        let message = Data(signatureDomain.utf8) + canonical
        let sigBytes = try withDataIndependentTiming {
            try signer.sign(message)
        }
        return SignedSovereignPostureVector(
            posture: posture,
            payloadSHA256: digest,
            signatureAlgorithm: "ecdsa-p256-se",
            publicKey: signer.publicKeyBase64,
            signature: sigBytes.base64EncodedString()
        )
    }

    /// Signs `posture` with an Ed25519 signing key (used for cross-platform
    /// verification and tests without Secure Enclave hardware).
    public static func sign(
        _ posture: SovereignPostureVector,
        using key: Curve25519.Signing.PrivateKey
    ) throws -> SignedSovereignPostureVector {
        let canonical = try posture.canonicalJSON()
        let digest = Data(SHA256.hash(data: canonical)).map { String(format: "%02x", $0) }.joined()
        let message = Data(signatureDomain.utf8) + canonical
        let sigBytes = try withDataIndependentTiming {
            try key.signature(for: message)
        }
        return SignedSovereignPostureVector(
            posture: posture,
            payloadSHA256: digest,
            signatureAlgorithm: "ed25519",
            publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
            signature: sigBytes.base64EncodedString()
        )
    }

    /// Verifies both the canonical payload SHA-256 digest and the Ed25519
    /// signature against the embedded (or expected) Ed25519 public key.
    public func verifyEd25519(expectedPublicKey: Curve25519.Signing.PublicKey? = nil) -> Bool {
        guard signatureAlgorithm == "ed25519",
              let canonical = try? posture.canonicalJSON(),
              let sigData = Data(base64Encoded: signature),
              let pubData = Data(base64Encoded: publicKey),
              let embeddedKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else { return false }

        if let expectedPublicKey, expectedPublicKey.rawRepresentation != embeddedKey.rawRepresentation {
            return false
        }

        let computedDigest = Data(SHA256.hash(data: canonical)).map { String(format: "%02x", $0) }.joined()
        guard computedDigest == payloadSHA256 else { return false }

        let message = Data(Self.signatureDomain.utf8) + canonical
        return withDataIndependentTiming {
            embeddedKey.isValidSignature(sigData, for: message)
        }
    }
}
