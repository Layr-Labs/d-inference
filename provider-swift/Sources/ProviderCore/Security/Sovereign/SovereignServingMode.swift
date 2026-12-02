import DarkbloomProcessHardening
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

// MARK: - Apple Silicon Generation Floor (M3+ + FEAT_DIT)

/// Apple Silicon generation classification used for ZTEP v0 Sovereign Serving
/// Mode (`darkbloom-mac-sovereign`) admission.
///
/// M1 and M2 are strictly excluded from Sovereign Serving Mode due to:
/// - **LeftoverLocals (CVE-2023-4969):** unpatched GPU threadgroup memory leak
///   in M1/M2 silicon (fixed in silicon starting with M3/A17).
/// - **GoFetch (USENIX Sec'24):** `PSTATE.DIT` does NOT disable the Data
///   Memory-Dependent Prefetcher (DMP) on M1/M2 (fixed starting with M3).
/// - **SPTM:** M1 uses PPL rather than Secure Page Table Monitor (M2+).
public enum AppleSiliconGeneration: Int, Codable, Sendable, Equatable, Comparable {
    case unknown = 0
    case m1 = 1
    case m2 = 2
    case m3 = 3
    case m4 = 4
    case m5 = 5
    case m6 = 6

    public static func < (lhs: AppleSiliconGeneration, rhs: AppleSiliconGeneration) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var wireName: String {
        switch self {
        case .unknown: return "unknown"
        case .m1: return "M1"
        case .m2: return "M2"
        case .m3: return "M3"
        case .m4: return "M4"
        case .m5: return "M5"
        case .m6: return "M6"
        }
    }

    /// True iff this generation meets the ZTEP v0 Sovereign Serving Mode silicon
    /// floor (`>= M3`).
    public var meetsSovereignFloor: Bool {
        self >= .m3
    }
}

public struct SiliconGenerationAssessment: Sendable, Equatable {
    public let hardwareModel: String
    public let cpuBrandString: String
    public let generation: AppleSiliconGeneration
    public let featDITSupported: Bool
    public let mieHardwareSupported: Bool
    public let isSovereignEligible: Bool
    public let refusalReason: String?

    public init(
        hardwareModel: String,
        cpuBrandString: String,
        generation: AppleSiliconGeneration,
        featDITSupported: Bool,
        mieHardwareSupported: Bool,
        isSovereignEligible: Bool,
        refusalReason: String?
    ) {
        self.hardwareModel = hardwareModel
        self.cpuBrandString = cpuBrandString
        self.generation = generation
        self.featDITSupported = featDITSupported
        self.mieHardwareSupported = mieHardwareSupported
        self.isSovereignEligible = isSovereignEligible
        self.refusalReason = refusalReason
    }
}

/// Evaluates the Apple Silicon generation floor (`M3+` AND `hw.optional.arm.FEAT_DIT == 1`)
/// from `hw.model`, `machdep.cpu.brand_string`, and ARM feature sysctls.
public enum AppleSiliconFloorEvaluator: Sendable {
    /// Parses generation from `machdep.cpu.brand_string` (e.g. `"Apple M5 Max"`).
    public static func generationFromBrandString(_ brandString: String) -> AppleSiliconGeneration {
        let lower = brandString.lowercased()
        guard lower.contains("apple") else { return .unknown }
        if lower.contains("m6") { return .m6 }
        if lower.contains("m5") { return .m5 }
        if lower.contains("m4") { return .m4 }
        if lower.contains("m3") { return .m3 }
        if lower.contains("m2") { return .m2 }
        if lower.contains("m1") { return .m1 }
        return .unknown
    }

    /// Parses generation from Apple `hw.model` identifiers (e.g. `Mac17,7` -> M5,
    /// `Mac16,*` -> M4, `Mac15,*` -> M3, `Mac14,*` -> M2, `Mac13,*` / legacy M1 -> M1).
    public static func generationFromHardwareModel(_ hwModel: String) -> AppleSiliconGeneration {
        let trimmed = hwModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("MacBookAir10,")
            || trimmed.hasPrefix("MacBookPro17,")
            || trimmed.hasPrefix("MacBookPro18,")
            || trimmed.hasPrefix("Macmini9,")
            || trimmed.hasPrefix("iMac21,")
        {
            return .m1
        }
        guard trimmed.hasPrefix("Mac") else { return .unknown }
        let suffix = trimmed.dropFirst(3)
        guard let commaIndex = suffix.firstIndex(of: ","),
              let major = Int(suffix[..<commaIndex])
        else { return .unknown }

        switch major {
        case 13: return .m1
        case 14: return .m2
        case 15: return .m3
        case 16: return .m4
        case 17: return .m5
        case 18...: return .m6
        default: return .unknown
        }
    }

    /// Pure fail-closed evaluator combining `hw.model`, `machdep.cpu.brand_string`,
    /// `hw.optional.arm.FEAT_DIT`, and `hw.optional.arm.FEAT_MTE4`.
    ///
    /// When both `brandString` and `hardwareModel` resolve to known generations,
    /// takes the conservative minimum so a mismatched identifier can never
    /// elevate an M1/M2 machine above the M3+ floor.
    public static func evaluate(
        hardwareModel: String,
        cpuBrandString: String,
        featDITSupported: Bool,
        mieHardwareSupported: Bool = false
    ) -> SiliconGenerationAssessment {
        let fromBrand = generationFromBrandString(cpuBrandString)
        let fromModel = generationFromHardwareModel(hardwareModel)

        let resolved: AppleSiliconGeneration
        if fromBrand != .unknown && fromModel != .unknown {
            resolved = min(fromBrand, fromModel)
        } else if fromBrand != .unknown {
            resolved = fromBrand
        } else {
            resolved = fromModel
        }

        if resolved == .unknown {
            return SiliconGenerationAssessment(
                hardwareModel: hardwareModel,
                cpuBrandString: cpuBrandString,
                generation: .unknown,
                featDITSupported: featDITSupported,
                mieHardwareSupported: mieHardwareSupported,
                isSovereignEligible: false,
                refusalReason: "This Mac serves the standard tier. Sovereign needs Apple M3 or newer (unrecognized chip)."
            )
        }

        if !resolved.meetsSovereignFloor {
            return SiliconGenerationAssessment(
                hardwareModel: hardwareModel,
                cpuBrandString: cpuBrandString,
                generation: resolved,
                featDITSupported: featDITSupported,
                mieHardwareSupported: mieHardwareSupported,
                isSovereignEligible: false,
                refusalReason: "This Mac serves the standard tier. Sovereign needs Apple M3 or newer (GPU LeftoverLocals and GoFetch fixes)."
            )
        }

        if !featDITSupported {
            return SiliconGenerationAssessment(
                hardwareModel: hardwareModel,
                cpuBrandString: cpuBrandString,
                generation: resolved,
                featDITSupported: false,
                mieHardwareSupported: mieHardwareSupported,
                isSovereignEligible: false,
                refusalReason: "This Mac serves the standard tier. Sovereign requires ARM FEAT_DIT support for constant-time crypto."
            )
        }

        return SiliconGenerationAssessment(
            hardwareModel: hardwareModel,
            cpuBrandString: cpuBrandString,
            generation: resolved,
            featDITSupported: true,
            mieHardwareSupported: mieHardwareSupported,
            isSovereignEligible: true,
            refusalReason: nil
        )
    }

    /// Probes the local Mac via Darwin `sysctlbyname`.
    public static func detectLive() -> SiliconGenerationAssessment {
        #if canImport(Darwin)
        let hwModel = readSysctlString("hw.model") ?? ""
        let brand = readSysctlString("machdep.cpu.brand_string") ?? ""
        let featDIT = (readSysctlInt32("hw.optional.arm.FEAT_DIT") ?? 0) == 1
        let featMTE4 = (readSysctlInt32("hw.optional.arm.FEAT_MTE4") ?? 0) == 1
        return evaluate(
            hardwareModel: hwModel,
            cpuBrandString: brand,
            featDITSupported: featDIT,
            mieHardwareSupported: featMTE4
        )
        #else
        return evaluate(
            hardwareModel: "",
            cpuBrandString: "",
            featDITSupported: false,
            mieHardwareSupported: false
        )
        #endif
    }

    #if canImport(Darwin)
    /// Reads `kern.osversion` locally (e.g. `"26A428"`). On consumer Macs this
    /// is ALWAYS labeled `tcb_up_to_date_source = "provider_asserted"`.
    public static func localOSBuild() -> String? {
        readSysctlString("kern.osversion")
    }

    private static func readSysctlString(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &buf, &size, nil, 0) == 0 else { return nil }
        let nulIndex = buf.firstIndex(of: 0) ?? buf.endIndex
        return String(decoding: buf[..<nulIndex], as: UTF8.self)
    }

    private static func readSysctlInt32(_ key: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(key, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }
    #else
    public static func localOSBuild() -> String? { nil }
    #endif
}

// MARK: - Sovereign Serving Policy & Fail-Closed Gate

public enum TLSServerPinMode: String, Codable, Sendable, Equatable {
    case failClosed = "fail_closed"
    case warnOnly = "warn_only"
}

public enum SealedCacheMetadataMode: String, Codable, Sendable, Equatable {
    case only
    case dual
    case off
}

public enum SovereignPrefixCacheMode: String, Codable, Sendable, Equatable {
    case memoryOnly = "memory_only"
    case ssdAllowed = "ssd_allowed"
}

public enum SovereignWeightLoadingMode: String, Codable, Sendable, Equatable {
    case authenticatedAnonymousMemory = "authenticated_anonymous_memory"
    case legacyFileBacked = "legacy_file_backed"
}

/// Complete fail-closed policy snapshot evaluated before a provider may register
/// or serve in ZTEP v0 Sovereign Serving Mode (`tier: darkbloom-mac-sovereign`).
///
/// **Zero fail-open defaults:** every field MUST be explicitly supplied by a
/// live collector or explicit test fixture so an omitted field can never
/// silently pass sovereign admission.
public struct SovereignServingPolicy: Sendable, Equatable {
    public var startupHardening: ProcessStartupHardening.Outcome
    public var metalDevice: MetalCaptureGuard.VerifiedDevice?
    public var siliconAssessment: SiliconGenerationAssessment
    public var tlsServerPinMode: TLSServerPinMode
    public var requireCoordinatorSignature: Bool
    public var pinnedSigningKeyCount: Int
    public var jwsVerifiedBeforeECDH: Bool
    public var ditGuardEnabled: Bool
    public var sealedCacheMetadataMode: SealedCacheMetadataMode
    public var prefixCacheMode: SovereignPrefixCacheMode
    public var idleKVEncryptionEnabled: Bool
    public var gpuKVZeroOnRelease: Bool
    public var weightLoadingMode: SovereignWeightLoadingMode
    public var fileBackedMMapForbidden: Bool
    public var whisperLeakConfig: WhisperLeakConfig
    public var suppressCleartextUsage: Bool
    public var suppressLocalUsageHistory: Bool
    public var sipEnabled: Bool
    public var secureBootFull: Bool
    public var hardenedRuntimeEnabled: Bool

    public init(
        startupHardening: ProcessStartupHardening.Outcome,
        metalDevice: MetalCaptureGuard.VerifiedDevice?,
        siliconAssessment: SiliconGenerationAssessment,
        tlsServerPinMode: TLSServerPinMode,
        requireCoordinatorSignature: Bool,
        pinnedSigningKeyCount: Int,
        jwsVerifiedBeforeECDH: Bool,
        ditGuardEnabled: Bool,
        sealedCacheMetadataMode: SealedCacheMetadataMode,
        prefixCacheMode: SovereignPrefixCacheMode,
        idleKVEncryptionEnabled: Bool,
        gpuKVZeroOnRelease: Bool,
        weightLoadingMode: SovereignWeightLoadingMode,
        fileBackedMMapForbidden: Bool,
        whisperLeakConfig: WhisperLeakConfig,
        suppressCleartextUsage: Bool,
        suppressLocalUsageHistory: Bool,
        sipEnabled: Bool,
        secureBootFull: Bool,
        hardenedRuntimeEnabled: Bool
    ) {
        self.startupHardening = startupHardening
        self.metalDevice = metalDevice
        self.siliconAssessment = siliconAssessment
        self.tlsServerPinMode = tlsServerPinMode
        self.requireCoordinatorSignature = requireCoordinatorSignature
        self.pinnedSigningKeyCount = pinnedSigningKeyCount
        self.jwsVerifiedBeforeECDH = jwsVerifiedBeforeECDH
        self.ditGuardEnabled = ditGuardEnabled
        self.sealedCacheMetadataMode = sealedCacheMetadataMode
        self.prefixCacheMode = prefixCacheMode
        self.idleKVEncryptionEnabled = idleKVEncryptionEnabled
        self.gpuKVZeroOnRelease = gpuKVZeroOnRelease
        self.weightLoadingMode = weightLoadingMode
        self.fileBackedMMapForbidden = fileBackedMMapForbidden
        self.whisperLeakConfig = whisperLeakConfig
        self.suppressCleartextUsage = suppressCleartextUsage
        self.suppressLocalUsageHistory = suppressLocalUsageHistory
        self.sipEnabled = sipEnabled
        self.secureBootFull = secureBootFull
        self.hardenedRuntimeEnabled = hardenedRuntimeEnabled
    }
}

public enum SovereignPolicyViolation: String, Codable, Sendable, Equatable, Hashable {
    case inheritedExceptionPortsNotCleared = "inherited_exception_ports_not_cleared"
    case environmentNotScrubbedPreMetal = "environment_not_scrubbed_pre_metal"
    case ptDenyAttachNotActive = "pt_deny_attach_not_active"
    case rlimitCoreNotZero = "rlimit_core_not_zero"
    case crashSignalsNotSuppressed = "crash_signals_not_suppressed"
    case metalDeviceUnverifiedOrWrapped = "metal_device_unverified_or_wrapped"
    case siliconBelowM3Floor = "silicon_below_m3_floor"
    case featDitUnsupported = "feat_dit_unsupported"
    case tlsPinNotFailClosed = "tls_pin_not_fail_closed"
    case coordinatorSignatureNotRequired = "coordinator_signature_not_required"
    case coordinatorSigningKeysEmpty = "coordinator_signing_keys_empty"
    case jwsNotVerifiedBeforeEcdh = "jws_not_verified_before_ecdh"
    case ditGuardDisabled = "dit_guard_disabled"
    case sealedCacheMetadataNotOnly = "sealed_cache_metadata_not_only"
    case prefixCacheNotMemoryOnly = "prefix_cache_not_memory_only"
    case idleKvEncryptionDisabled = "idle_kv_encryption_disabled"
    case gpuKvZeroOnReleaseDisabled = "gpu_kv_zero_on_release_disabled"
    case weightVaultNotAuthenticatedAnonymous = "weight_vault_not_authenticated_anonymous"
    case fileBackedMmapNotForbidden = "file_backed_mmap_not_forbidden"
    case whisperLeakPaddingDisabled = "whisper_leak_padding_disabled"
    case whisperLeakTickCoalescingDisabled = "whisper_leak_tick_coalescing_disabled"
    case cleartextUsageNotSuppressed = "cleartext_usage_not_suppressed"
    case localUsageHistoryNotSuppressed = "local_usage_history_not_suppressed"
    case sipNotEnabled = "sip_not_enabled"
    case secureBootNotFull = "secure_boot_not_full"
    case hardenedRuntimeNotEnabled = "hardened_runtime_not_enabled"
}

/// Maps `SovereignPolicyViolation` codes to concise, actionable operator
/// remediation instructions (one line per check category, deduplicated).
public enum SovereignRemediation: Sendable {
    public static func line(for violation: SovereignPolicyViolation) -> String {
        switch violation {
        case .sipNotEnabled:
            return "SIP is disabled: restart into Recovery → Terminal → `csrutil enable`."
        case .secureBootNotFull:
            return "Secure Boot is not Full Security: restart into Recovery → Startup Security Utility → Full Security."
        case .siliconBelowM3Floor:
            return "This Mac serves the standard tier. Sovereign needs Apple M3 or newer (GPU LeftoverLocals and GoFetch fixes)."
        case .featDitUnsupported:
            return "This Mac serves the standard tier. Sovereign requires ARM FEAT_DIT constant-time hardware support."
        case .metalDeviceUnverifiedOrWrapped:
            return "Metal capture or debug wrapper active: unset `METAL_CAPTURE_ENABLED`/`MTL_*`, quit Xcode GPU capture, then restart Darkbloom."
        case .hardenedRuntimeNotEnabled:
            return "Hardened Runtime or official signature missing: reinstall with the official Darkbloom installer."
        case .tlsPinNotFailClosed:
            return "A local TLS proxy or root CA is intercepting the coordinator connection. Remove it to enable Sovereign tier."
        case .coordinatorSigningKeysEmpty, .coordinatorSignatureNotRequired, .jwsNotVerifiedBeforeEcdh:
            return "Coordinator request signing is not configured for this environment; serving the standard tier."
        case .inheritedExceptionPortsNotCleared, .environmentNotScrubbedPreMetal,
             .ptDenyAttachNotActive, .rlimitCoreNotZero, .crashSignalsNotSuppressed:
            return "Process startup hardening did not complete cleanly; restart Darkbloom or run `\(BuildEnvironment.current.cliName) doctor`."
        case .ditGuardDisabled:
            return "Constant-time DIT guard is disabled; serving the standard tier."
        case .sealedCacheMetadataNotOnly, .prefixCacheNotMemoryOnly,
             .idleKvEncryptionDisabled, .gpuKvZeroOnReleaseDisabled:
            return "Memory-only sealed cache hygiene is inactive; serving the standard tier."
        case .weightVaultNotAuthenticatedAnonymous, .fileBackedMmapNotForbidden:
            return "Disable file-backed mmap weight offload (`DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`) to enable Sovereign tier."
        case .whisperLeakPaddingDisabled, .whisperLeakTickCoalescingDisabled:
            return "Whisper Leak traffic padding and 25 ms tick coalescing are inactive; serving the standard tier."
        case .cleartextUsageNotSuppressed, .localUsageHistoryNotSuppressed:
            return "Local/cleartext usage suppression is inactive; serving the standard tier."
        }
    }

    public static func lines(for violations: [SovereignPolicyViolation]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for violation in violations {
            let text = line(for: violation)
            if seen.insert(text).inserted {
                result.append(text)
            }
        }
        return result
    }
}

public enum SovereignServingError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case policyViolations([SovereignPolicyViolation])

    public var description: String {
        switch self {
        case .policyViolations(let violations):
            let list = violations.map(\.rawValue).joined(separator: ", ")
            return "sovereign serving mode refused (fail-closed): \(list)"
        }
    }

    public var errorDescription: String? { description }
}

/// Central ZTEP v0 Sovereign Serving Mode policy evaluator and dev-only escape hatch.
///
/// Zero-setup consumer model: Sovereign Serving Mode auto-activates on every
/// compliant Apple M3+ Mac via `SovereignActivation.activateForServing()` with
/// no environment variable or upfront setup required. Set
/// `DARKBLOOM_DISABLE_SOVEREIGN=1` only as a local developer debugging escape hatch.
public enum SovereignServingMode: Sendable {
    public static let tierName = "darkbloom-mac-sovereign"
    public static let standardTierName = "standard"
    public static let disableEnvironmentKey = "DARKBLOOM_DISABLE_SOVEREIGN"

    /// True iff an operator/developer explicitly disabled Sovereign Serving Mode
    /// via `DARKBLOOM_DISABLE_SOVEREIGN=1` (dev debugging escape hatch only).
    public static func isDisabledByOperator(
        in environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[disableEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else { return false }
        return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
    }

    /// Evaluates every ZTEP v0 predicate fail-closed and returns all violations
    /// (empty array iff the provider is admissible for `darkbloom-mac-sovereign`).
    public static func evaluateViolations(_ policy: SovereignServingPolicy) -> [SovereignPolicyViolation] {
        var violations: [SovereignPolicyViolation] = []

        if !policy.startupHardening.isClean { violations.append(.inheritedExceptionPortsNotCleared) }
        if !policy.startupHardening.environmentScrubbed { violations.append(.environmentNotScrubbedPreMetal) }
        if !policy.startupHardening.antiDebugEnabled { violations.append(.ptDenyAttachNotActive) }
        if !policy.startupHardening.coreDumpsDisabled { violations.append(.rlimitCoreNotZero) }
        if !policy.startupHardening.crashSignalsSuppressed { violations.append(.crashSignalsNotSuppressed) }

        if let device = policy.metalDevice {
            if (try? MetalCaptureGuard.evaluate(
                deviceName: device.deviceName,
                deviceClassName: device.deviceClassName,
                supportsGPUTraceDocument: device.supportsGPUTraceDocument
            )) == nil {
                violations.append(.metalDeviceUnverifiedOrWrapped)
            }
        } else {
            violations.append(.metalDeviceUnverifiedOrWrapped)
        }

        if !policy.siliconAssessment.generation.meetsSovereignFloor {
            violations.append(.siliconBelowM3Floor)
        }
        if !policy.siliconAssessment.featDITSupported {
            violations.append(.featDitUnsupported)
        }

        if policy.tlsServerPinMode != .failClosed {
            violations.append(.tlsPinNotFailClosed)
        }
        if !policy.requireCoordinatorSignature {
            violations.append(.coordinatorSignatureNotRequired)
        }
        if policy.pinnedSigningKeyCount <= 0 {
            violations.append(.coordinatorSigningKeysEmpty)
        }
        if !policy.jwsVerifiedBeforeECDH {
            violations.append(.jwsNotVerifiedBeforeEcdh)
        }
        if !policy.ditGuardEnabled {
            violations.append(.ditGuardDisabled)
        }
        if policy.sealedCacheMetadataMode != .only {
            violations.append(.sealedCacheMetadataNotOnly)
        }
        if policy.prefixCacheMode != .memoryOnly {
            violations.append(.prefixCacheNotMemoryOnly)
        }
        if !policy.idleKVEncryptionEnabled {
            violations.append(.idleKvEncryptionDisabled)
        }
        if !policy.gpuKVZeroOnRelease {
            violations.append(.gpuKvZeroOnReleaseDisabled)
        }
        if policy.weightLoadingMode != .authenticatedAnonymousMemory {
            violations.append(.weightVaultNotAuthenticatedAnonymous)
        }
        if !policy.fileBackedMMapForbidden {
            violations.append(.fileBackedMmapNotForbidden)
        }
        if !policy.whisperLeakConfig.enabled
            || (try? WhisperLeakPadder.validateBucketSize(policy.whisperLeakConfig.bucketSizeBytes)) == nil
        {
            violations.append(.whisperLeakPaddingDisabled)
        }
        if !policy.whisperLeakConfig.tickCoalescingEnabled
            || policy.whisperLeakConfig.tickIntervalMilliseconds <= 0
        {
            violations.append(.whisperLeakTickCoalescingDisabled)
        }
        if !policy.suppressCleartextUsage {
            violations.append(.cleartextUsageNotSuppressed)
        }
        if !policy.suppressLocalUsageHistory {
            violations.append(.localUsageHistoryNotSuppressed)
        }
        if !policy.sipEnabled {
            violations.append(.sipNotEnabled)
        }
        if !policy.secureBootFull {
            violations.append(.secureBootNotFull)
        }
        if !policy.hardenedRuntimeEnabled {
            violations.append(.hardenedRuntimeNotEnabled)
        }

        return violations
    }

    /// Throws `SovereignServingError.policyViolations` unless every ZTEP v0
    /// predicate passes.
    public static func enforce(_ policy: SovereignServingPolicy) throws {
        let violations = evaluateViolations(policy)
        if !violations.isEmpty {
            throw SovereignServingError.policyViolations(violations)
        }
    }
}

// MARK: - Sovereign Cleartext Usage Suppression

/// Sanitizes top-level cleartext `UsageInfo` on `inference_complete` when
/// serving the sovereign tier AND the coordinator settles from `encrypted_usage`.
/// Non-sovereign serving (and coordinators not yet settling from `encrypted_usage`)
/// always receive untouched billing usage.
public enum SovereignUsageSanitizer: Sendable {
    public static func wireCleartextUsage(
        _ usage: UsageInfo,
        sovereignTier: Bool,
        encryptedUsagePresent: Bool = true,
        coordinatorSettlesFromEncryptedUsage: Bool = true
    ) -> UsageInfo {
        guard sovereignTier, encryptedUsagePresent, coordinatorSettlesFromEncryptedUsage else {
            return usage
        }
        return UsageInfo(
            promptTokens: 0,
            completionTokens: 0,
            reasoningTokens: 0,
            cacheOutcome: nil,
            cacheTier: nil,
            cachedTokens: nil,
            prefillTokensSaved: nil,
            cacheStageMs: nil
        )
    }

    public static func shouldWriteLocalUsageHistory(sovereignTier: Bool) -> Bool {
        !sovereignTier
    }
}
