#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Provenance source of the locally reported OS build (`os_build` / `TCBUpToDate`)
/// on consumer Apple Silicon Macs (`darkbloom-mac-sovereign`).
///
/// **Honesty invariant:** Apple App Attest on macOS 27 hardware-attests SIP +
/// Full Security (`mac_acl` `rsec=1`) and `Darkbloom.app` CDHash, **NOT** the
/// macOS build number. Locally reading `kern.osversion` on a consumer Mac MUST
/// ALWAYS be labeled `"provider_asserted"` (or `"unknown"` if unread).
public enum TCBUpToDateSource: String, Codable, Sendable, Equatable {
    case providerAsserted = "provider_asserted"
    case unknown
}

/// Wire-serializable ZTEP v0 Sovereign Serving Mode posture vector reported at
/// registration and reflected in `darkbloom-platform`'s coordinator admission
/// schema (`tier = "darkbloom-mac-sovereign"`).
///
/// **100% Honesty Invariant (R2-P0-2):** Every boolean MUST reflect the real
/// live runtime state. Unwired/deferred controls (`non_mmap_weight_vault`,
/// `idle_kv_encrypted`, `gpu_kv_zero_on_release`, `cleartext_usage_suppressed`)
/// report `false` honestly until their live execution paths are wired.
public struct SovereignPostureVector: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let sovereignTierName = "darkbloom-mac-sovereign"

    public var schemaVersion: Int
    public var tier: String

    // Process & Metal capture hardening (live-enforced)
    public var environmentScrubbedPreMetal: Bool
    public var metalDeviceClass: String
    public var metalCaptureBlocked: Bool
    public var inheritedExceptionPortsCleared: Bool
    public var ptDenyAttachEnabled: Bool
    public var rlimitCoreZero: Bool
    public var crashSignalsSuppressed: Bool

    // Network, JWS-before-ECDH, GoFetch DIT, and cache hygiene
    public var tlsSpkiPinFailClosed: Bool
    public var coordinatorJwsRequired: Bool
    public var jwsVerifiedBeforeEcdh: Bool
    public var ditGuardEnabled: Bool
    public var sealedCacheMetadataMode: String
    public var memoryOnlyPrefixCache: Bool
    public var idleKvEncrypted: Bool
    public var gpuKvZeroOnRelease: Bool

    // Weight verification & non-mmap vault honesty
    public var weightManifestVerified: Bool
    public var nonMmapWeightVault: Bool
    public var pleSsdMmapOffloadDisabled: Bool

    // Whisper Leak capability & negotiated state + usage suppression
    public var whisperLeakV1Supported: Bool
    public var whisperLeakPaddingEnabled: Bool
    public var whisperLeakPaddingBucketBytes: Int
    public var whisperLeakTickMs: Int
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
        case memoryOnlyPrefixCache = "memory_only_prefix_cache"
        case idleKvEncrypted = "idle_kv_encrypted"
        case gpuKvZeroOnRelease = "gpu_kv_zero_on_release"
        case weightManifestVerified = "weight_manifest_verified"
        case nonMmapWeightVault = "non_mmap_weight_vault"
        case pleSsdMmapOffloadDisabled = "ple_ssd_mmap_offload_disabled"
        case whisperLeakV1Supported = "whisper_leak_v1_supported"
        case whisperLeakPaddingEnabled = "whisper_leak_padding_enabled"
        case whisperLeakPaddingBucketBytes = "whisper_leak_padding_bucket_bytes"
        case whisperLeakTickMs = "whisper_leak_tick_ms"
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
        tier: String = sovereignTierName,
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
        memoryOnlyPrefixCache: Bool,
        idleKvEncrypted: Bool,
        gpuKvZeroOnRelease: Bool,
        weightManifestVerified: Bool,
        nonMmapWeightVault: Bool,
        pleSsdMmapOffloadDisabled: Bool,
        whisperLeakV1Supported: Bool,
        whisperLeakPaddingEnabled: Bool,
        whisperLeakPaddingBucketBytes: Int,
        whisperLeakTickMs: Int,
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
        self.memoryOnlyPrefixCache = memoryOnlyPrefixCache
        self.idleKvEncrypted = idleKvEncrypted
        self.gpuKvZeroOnRelease = gpuKvZeroOnRelease
        self.weightManifestVerified = weightManifestVerified
        self.nonMmapWeightVault = nonMmapWeightVault
        self.pleSsdMmapOffloadDisabled = pleSsdMmapOffloadDisabled
        self.whisperLeakV1Supported = whisperLeakV1Supported
        self.whisperLeakPaddingEnabled = whisperLeakPaddingEnabled
        self.whisperLeakPaddingBucketBytes = whisperLeakPaddingBucketBytes
        self.whisperLeakTickMs = whisperLeakTickMs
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

    /// Constructs a truthful `SovereignPostureVector` from live runtime state.
    ///
    /// Wire-enforcement fields (`coordinator_jws_required`, `jws_verified_before_ecdh`,
    /// `sealed_cache_metadata_mode`) reflect `sovereignWireNegotiated` (false /
    /// `"unnegotiated"` before `register_ack.sovereign_accepted == true`, and true /
    /// `"only"` once negotiated), so the posture never claims wire enforcement is
    /// live before the coordinator activates it.
    ///
    /// Locally read `osBuild` (`kern.osversion`) is ALWAYS labeled
    /// `tcbUpToDateSource = .providerAsserted` (or `.unknown` if nil).
    public static func from(
        policy: SovereignServingPolicy,
        sovereignWireNegotiated: Bool,
        whisperLeakNegotiatedActive: Bool,
        osBuild: String? = AppleSiliconFloorEvaluator.localOSBuild(),
        capturedAt: Date = Date()
    ) -> SovereignPostureVector {
        let normalizedBuild = osBuild?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasOSBuild = (normalizedBuild?.isEmpty == false)
        let tcbSource: TCBUpToDateSource = hasOSBuild ? .providerAsserted : .unknown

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

        let wireEnforced = sovereignWireNegotiated
            && policy.requireCoordinatorSignature
            && policy.pinnedSigningKeyCount > 0
            && policy.jwsVerifiedBeforeECDH
        let wlSupported = policy.whisperLeakConfig.enabled
        let wlActive = wlSupported && sovereignWireNegotiated && whisperLeakNegotiatedActive
        return SovereignPostureVector(
            schemaVersion: currentSchemaVersion,
            tier: sovereignTierName,
            environmentScrubbedPreMetal: policy.startupHardening.environmentScrubbed,
            metalDeviceClass: deviceClass,
            metalCaptureBlocked: metalVerified,
            inheritedExceptionPortsCleared: policy.startupHardening.isClean,
            ptDenyAttachEnabled: policy.startupHardening.antiDebugEnabled,
            rlimitCoreZero: policy.startupHardening.coreDumpsDisabled,
            crashSignalsSuppressed: policy.startupHardening.crashSignalsSuppressed,
            tlsSpkiPinFailClosed: policy.coordinatorHostPinned && policy.tlsServerPinMode == .failClosed,
            coordinatorJwsRequired: wireEnforced,
            jwsVerifiedBeforeEcdh: wireEnforced,
            ditGuardEnabled: policy.ditGuardEnabled,
            sealedCacheMetadataMode: wireEnforced ? policy.sealedCacheMetadataMode.rawValue : "unnegotiated",
            memoryOnlyPrefixCache: policy.prefixCacheMode == .memoryOnly,
            idleKvEncrypted: policy.idleKVEncryptedActive,
            gpuKvZeroOnRelease: policy.gpuKVZeroOnReleaseActive,
            weightManifestVerified: policy.weightManifestVerified,
            nonMmapWeightVault: policy.nonMMapWeightVaultActive,
            pleSsdMmapOffloadDisabled: policy.pleSSDMMapOffloadDisabled,
            whisperLeakV1Supported: wlSupported,
            whisperLeakPaddingEnabled: wlActive,
            whisperLeakPaddingBucketBytes: wlActive ? policy.whisperLeakConfig.bucketSizeBytes : 0,
            whisperLeakTickMs: (wlActive && policy.whisperLeakConfig.tickCoalescingEnabled)
                ? policy.whisperLeakConfig.tickIntervalMilliseconds : 0,
            cleartextUsageSuppressed: policy.cleartextUsageSuppressedActive,
            localUsageHistorySuppressed: policy.suppressLocalUsageHistory,
            siliconGeneration: policy.siliconAssessment.generation.wireName,
            siliconTierEligible: policy.siliconAssessment.isSovereignEligible,
            featDitSupported: policy.siliconAssessment.featDITSupported,
            mieHardwareSupported: policy.siliconAssessment.mieHardwareSupported,
            sipEnabled: policy.sipEnabled,
            secureBootFull: policy.secureBootFull,
            hardenedRuntimeEnabled: policy.hardenedRuntimeEnabled,
            osBuild: hasOSBuild ? normalizedBuild : nil,
            tcbUpToDateSource: tcbSource,
            teeAttested: "unknown",
            gpuAttested: "unknown",
            capturedAtUnixMs: Int64(capturedAt.timeIntervalSince1970 * 1000)
        )
    }

    /// Deterministic sorted-keys UTF-8 JSON bytes shipped verbatim as `posture_b64`.
    public func canonicalJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Non-tautological admission check mirroring coordinator-side ZTEP v0
    /// validation for every genuinely enforced v0 control.
    ///
    /// Pass `requireWireEnforcement: false` when evaluating a pre-`register_ack`
    /// host posture, or `true` (default) when evaluating a post-`register_ack`
    /// bound posture for sovereign routing admission.
    public func admissionViolations(requireWireEnforcement: Bool = true) -> [SovereignPolicyViolation] {
        var violations: [SovereignPolicyViolation] = []
        if schemaVersion != Self.currentSchemaVersion || tier != Self.sovereignTierName {
            violations.append(.invalidSchemaOrTier)
        }
        if !inheritedExceptionPortsCleared { violations.append(.inheritedExceptionPortsNotCleared) }
        if !environmentScrubbedPreMetal { violations.append(.environmentNotScrubbedPreMetal) }
        if !ptDenyAttachEnabled { violations.append(.ptDenyAttachNotActive) }
        if !rlimitCoreZero { violations.append(.rlimitCoreNotZero) }
        if !crashSignalsSuppressed { violations.append(.crashSignalsNotSuppressed) }
        if !metalCaptureBlocked || !MetalCaptureGuard.isAuthenticNativeAGXClassName(metalDeviceClass) {
            violations.append(.metalDeviceUnverifiedOrWrapped)
        }
        if !siliconTierEligible { violations.append(.siliconBelowM3Floor) }
        if !featDitSupported { violations.append(.featDitUnsupported) }
        if !tlsSpkiPinFailClosed { violations.append(.tlsPinNotFailClosed) }
        if requireWireEnforcement {
            if !coordinatorJwsRequired { violations.append(.coordinatorSignatureNotRequired) }
            if !jwsVerifiedBeforeEcdh { violations.append(.jwsNotVerifiedBeforeEcdh) }
            if sealedCacheMetadataMode != SealedCacheMetadataMode.only.rawValue {
                violations.append(.sealedCacheMetadataNotOnly)
            }
        }
        if !ditGuardEnabled { violations.append(.ditGuardDisabled) }
        if !memoryOnlyPrefixCache { violations.append(.prefixCacheNotMemoryOnly) }
        if !pleSsdMmapOffloadDisabled { violations.append(.pleSsdMmapOffloadEnabled) }
        if !localUsageHistorySuppressed { violations.append(.localUsageHistoryNotSuppressed) }
        if !sipEnabled { violations.append(.sipNotEnabled) }
        if !secureBootFull { violations.append(.secureBootNotFull) }
        if !hardenedRuntimeEnabled { violations.append(.hardenedRuntimeNotEnabled) }
        return violations
    }

    public var isHostPostureAdmissible: Bool {
        schemaVersion == Self.currentSchemaVersion
            && tier == Self.sovereignTierName
            && teeAttested == "unknown"
            && gpuAttested == "unknown"
            && admissionViolations(requireWireEnforcement: false).isEmpty
    }

    public var isAdmissibleForSovereignTier: Bool {
        schemaVersion == Self.currentSchemaVersion
            && tier == Self.sovereignTierName
            && teeAttested == "unknown"
            && gpuAttested == "unknown"
            && admissionViolations(requireWireEnforcement: true).isEmpty
    }
}

/// Cross-repo canonical wire envelope binding exact `posture_b64` bytes and a
/// fresh `coordinator_nonce` via length-prefixed SHA-256:
///
/// ```
/// clientDataHash = SHA256(
///     "darkbloom.sovereign.posture.v1\0"
///     || be32(len(posture_bytes)) || posture_bytes
///     || be32(len(nonce_bytes))   || nonce_bytes
/// )
/// ```
///
/// Shipping the exact signed `posture_b64` bytes lets Go (`darkbloom-platform`)
/// hash and verify the exact byte slice without reproducing Swift JSON formatting,
/// and binds directly into Apple App Attest `generateAssertion(keyID, hash: clientDataHash)`.
public struct SignedSovereignPostureEnvelope: Codable, Sendable, Equatable {
    public static let clientDataDomain = Data("darkbloom.sovereign.posture.v1\0".utf8)

    public enum BindingMethod: String, Codable, Sendable, Equatable {
        case appAttestAssertion = "app_attest_assertion"
        case secureEnclaveP256 = "ecdsa-p256-se"
        case ed25519 = "ed25519"
    }

    /// Exact UTF-8 JSON bytes of `SovereignPostureVector` (base64-encoded).
    public let postureB64: String
    /// Per-connection/challenge nonce bound into `clientDataHash`.
    public let coordinatorNonce: String?
    /// Lowercase hex of length-prefixed `clientDataHash`.
    public let clientDataHashHex: String
    /// Hardware/cryptographic binding method (`app_attest_assertion`, `ecdsa-p256-se`, or `ed25519`).
    public let bindingMethod: BindingMethod
    /// App Attest key ID (when `bindingMethod == .appAttestAssertion`).
    public let appAttestKeyID: String?
    /// Base64 public key (when `bindingMethod == .secureEnclaveP256` or `.ed25519`).
    public let publicKey: String?
    /// Base64 App Attest CBOR assertion or ECDSA/Ed25519 signature over `clientDataHash`.
    public let assertionB64: String

    enum CodingKeys: String, CodingKey {
        case postureB64 = "posture_b64"
        case coordinatorNonce = "coordinator_nonce"
        case clientDataHashHex = "client_data_hash_hex"
        case bindingMethod = "binding_method"
        case appAttestKeyID = "app_attest_key_id"
        case publicKey = "public_key"
        case assertionB64 = "assertion_b64"
    }

    public init(
        postureB64: String,
        coordinatorNonce: String?,
        clientDataHashHex: String,
        bindingMethod: BindingMethod,
        appAttestKeyID: String? = nil,
        publicKey: String? = nil,
        assertionB64: String
    ) {
        self.postureB64 = postureB64
        self.coordinatorNonce = coordinatorNonce
        self.clientDataHashHex = clientDataHashHex
        self.bindingMethod = bindingMethod
        self.appAttestKeyID = appAttestKeyID
        self.publicKey = publicKey
        self.assertionB64 = assertionB64
    }

    /// Exact cross-repo length-prefixed digest:
    /// `SHA256("darkbloom.sovereign.posture.v1\0" || be32(len(posture_bytes)) || posture_bytes || be32(len(nonce)) || nonce)`
    public static func clientDataHash(postureBytes: Data, coordinatorNonce: String?) -> Data {
        let nonceBytes = Data((coordinatorNonce ?? "").utf8)
        var hasher = SHA256()
        hasher.update(data: clientDataDomain)
        var postureLenBE = UInt32(postureBytes.count).bigEndian
        withUnsafeBytes(of: &postureLenBE) { hasher.update(bufferPointer: $0) }
        hasher.update(data: postureBytes)
        var nonceLenBE = UInt32(nonceBytes.count).bigEndian
        withUnsafeBytes(of: &nonceLenBE) { hasher.update(bufferPointer: $0) }
        hasher.update(data: nonceBytes)
        return Data(hasher.finalize())
    }

    /// Hardware-anchored Apple App Attest binding: generates an App Attest
    /// assertion over `clientDataHash` bound to a fresh coordinator nonce.
    public static func bindWithAppAttest(
        _ posture: SovereignPostureVector,
        coordinatorNonce: String,
        keyID: String,
        generateAssertion: (String, Data) async throws -> Data
    ) async throws -> SignedSovereignPostureEnvelope {
        let postureBytes = try posture.canonicalJSON()
        let hash = clientDataHash(postureBytes: postureBytes, coordinatorNonce: coordinatorNonce)
        let assertion = try await generateAssertion(keyID, hash)
        return SignedSovereignPostureEnvelope(
            postureB64: postureBytes.base64EncodedString(),
            coordinatorNonce: coordinatorNonce,
            clientDataHashHex: hash.map { String(format: "%02x", $0) }.joined(),
            bindingMethod: .appAttestAssertion,
            appAttestKeyID: keyID,
            publicKey: nil,
            assertionB64: assertion.base64EncodedString()
        )
    }

    /// Signs `clientDataHash` with a hardware Secure Enclave `AttestationSigner`.
    public static func sign(
        _ posture: SovereignPostureVector,
        coordinatorNonce: String? = nil,
        using signer: any AttestationSigner
    ) throws -> SignedSovereignPostureEnvelope {
        let postureBytes = try posture.canonicalJSON()
        let hash = clientDataHash(postureBytes: postureBytes, coordinatorNonce: coordinatorNonce)
        let sigBytes = try signer.sign(hash)
        return SignedSovereignPostureEnvelope(
            postureB64: postureBytes.base64EncodedString(),
            coordinatorNonce: coordinatorNonce,
            clientDataHashHex: hash.map { String(format: "%02x", $0) }.joined(),
            bindingMethod: .secureEnclaveP256,
            appAttestKeyID: nil,
            publicKey: signer.publicKeyBase64,
            assertionB64: sigBytes.base64EncodedString()
        )
    }

    /// Signs `clientDataHash` with an Ed25519 private key inside `withDataIndependentTiming`
    /// (used for cross-platform verification and unit tests without SEP hardware).
    public static func sign(
        _ posture: SovereignPostureVector,
        coordinatorNonce: String? = nil,
        using key: Curve25519.Signing.PrivateKey
    ) throws -> SignedSovereignPostureEnvelope {
        let postureBytes = try posture.canonicalJSON()
        let hash = clientDataHash(postureBytes: postureBytes, coordinatorNonce: coordinatorNonce)
        let sigBytes = try withDataIndependentTiming {
            try key.signature(for: hash)
        }
        return SignedSovereignPostureEnvelope(
            postureB64: postureBytes.base64EncodedString(),
            coordinatorNonce: coordinatorNonce,
            clientDataHashHex: hash.map { String(format: "%02x", $0) }.joined(),
            bindingMethod: .ed25519,
            appAttestKeyID: nil,
            publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
            assertionB64: sigBytes.base64EncodedString()
        )
    }

    /// Decodes the raw `posture_b64` bytes into a `SovereignPostureVector`
    /// after confirming `clientDataHashHex` matches the raw bytes + nonce.
    public func decodeVerifiedPosture() -> SovereignPostureVector? {
        guard let rawBytes = Data(base64Encoded: postureB64) else { return nil }
        let expectedHash = Self.clientDataHash(postureBytes: rawBytes, coordinatorNonce: coordinatorNonce)
        let expectedHex = expectedHash.map { String(format: "%02x", $0) }.joined()
        guard expectedHex == clientDataHashHex else { return nil }
        return try? JSONDecoder().decode(SovereignPostureVector.self, from: rawBytes)
    }

    /// Verifies `clientDataHashHex` over exact `posture_b64` bytes +
    /// `coordinator_nonce` AND verifies the Ed25519 signature over `clientDataHash`.
    public func verifyEd25519(expectedPublicKey: Curve25519.Signing.PublicKey? = nil) -> Bool {
        guard bindingMethod == .ed25519,
              let rawBytes = Data(base64Encoded: postureB64),
              let sigData = Data(base64Encoded: assertionB64),
              let pubString = publicKey,
              let pubData = Data(base64Encoded: pubString),
              let embeddedKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        else { return false }

        if let expectedPublicKey, expectedPublicKey.rawRepresentation != embeddedKey.rawRepresentation {
            return false
        }

        let hash = Self.clientDataHash(postureBytes: rawBytes, coordinatorNonce: coordinatorNonce)
        let computedHex = hash.map { String(format: "%02x", $0) }.joined()
        guard computedHex == clientDataHashHex else { return false }

        return embeddedKey.isValidSignature(sigData, for: hash)
    }
}
