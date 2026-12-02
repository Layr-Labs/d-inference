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
    /// Reads `kern.osversion` locally (e.g. `"26A428"`). Always labeled
    /// `tcb_up_to_date_source = "provider_asserted"`.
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

/// Complete fail-closed policy snapshot evaluated before a provider arms local
/// ZTEP v0 host hardening and advertises `darkbloom-mac-sovereign`.
///
/// **Zero fail-open defaults:** every field MUST be explicitly supplied by a
/// live collector or explicit test fixture. Every capability boolean reflects
/// the real live mechanism (never asserting `true` for unwired controls).
public struct SovereignServingPolicy: Sendable, Equatable {
    public var startupHardening: ProcessStartupHardening.Outcome
    public var metalDevice: MetalCaptureGuard.VerifiedDevice?
    public var siliconAssessment: SiliconGenerationAssessment
    public var coordinatorHostPinned: Bool
    public var expectedCoordinatorHost: String
    public var actualCoordinatorHost: String
    public var tlsServerPinMode: TLSServerPinMode
    public var requireCoordinatorSignature: Bool
    public var pinnedSigningKeyCount: Int
    public var jwsVerifiedBeforeECDH: Bool
    public var ditGuardEnabled: Bool
    public var sealedCacheMetadataMode: SealedCacheMetadataMode
    public var prefixCacheMode: SovereignPrefixCacheMode
    public var idleKVEncryptedActive: Bool
    public var gpuKVZeroOnReleaseActive: Bool
    public var weightManifestVerified: Bool
    public var nonMMapWeightVaultActive: Bool
    public var fileBackedMMapForbidden: Bool
    public var whisperLeakConfig: WhisperLeakConfig
    public var cleartextUsageSuppressedActive: Bool
    public var suppressLocalUsageHistory: Bool
    public var sipEnabled: Bool
    public var secureBootFull: Bool
    public var secureBootUnknown: Bool
    public var hardenedRuntimeEnabled: Bool
    public var debuggerAttached: Bool

    public init(
        startupHardening: ProcessStartupHardening.Outcome,
        metalDevice: MetalCaptureGuard.VerifiedDevice?,
        siliconAssessment: SiliconGenerationAssessment,
        coordinatorHostPinned: Bool,
        expectedCoordinatorHost: String,
        actualCoordinatorHost: String,
        tlsServerPinMode: TLSServerPinMode,
        requireCoordinatorSignature: Bool,
        pinnedSigningKeyCount: Int,
        jwsVerifiedBeforeECDH: Bool,
        ditGuardEnabled: Bool,
        sealedCacheMetadataMode: SealedCacheMetadataMode,
        prefixCacheMode: SovereignPrefixCacheMode,
        idleKVEncryptedActive: Bool,
        gpuKVZeroOnReleaseActive: Bool,
        weightManifestVerified: Bool,
        nonMMapWeightVaultActive: Bool,
        fileBackedMMapForbidden: Bool,
        whisperLeakConfig: WhisperLeakConfig,
        cleartextUsageSuppressedActive: Bool,
        suppressLocalUsageHistory: Bool,
        sipEnabled: Bool,
        secureBootFull: Bool,
        secureBootUnknown: Bool,
        hardenedRuntimeEnabled: Bool,
        debuggerAttached: Bool
    ) {
        self.startupHardening = startupHardening
        self.metalDevice = metalDevice
        self.siliconAssessment = siliconAssessment
        self.coordinatorHostPinned = coordinatorHostPinned
        self.expectedCoordinatorHost = expectedCoordinatorHost
        self.actualCoordinatorHost = actualCoordinatorHost
        self.tlsServerPinMode = tlsServerPinMode
        self.requireCoordinatorSignature = requireCoordinatorSignature
        self.pinnedSigningKeyCount = pinnedSigningKeyCount
        self.jwsVerifiedBeforeECDH = jwsVerifiedBeforeECDH
        self.ditGuardEnabled = ditGuardEnabled
        self.sealedCacheMetadataMode = sealedCacheMetadataMode
        self.prefixCacheMode = prefixCacheMode
        self.idleKVEncryptedActive = idleKVEncryptedActive
        self.gpuKVZeroOnReleaseActive = gpuKVZeroOnReleaseActive
        self.weightManifestVerified = weightManifestVerified
        self.nonMMapWeightVaultActive = nonMMapWeightVaultActive
        self.fileBackedMMapForbidden = fileBackedMMapForbidden
        self.whisperLeakConfig = whisperLeakConfig
        self.cleartextUsageSuppressedActive = cleartextUsageSuppressedActive
        self.suppressLocalUsageHistory = suppressLocalUsageHistory
        self.sipEnabled = sipEnabled
        self.secureBootFull = secureBootFull
        self.secureBootUnknown = secureBootUnknown
        self.hardenedRuntimeEnabled = hardenedRuntimeEnabled
        self.debuggerAttached = debuggerAttached
    }
}

public enum SovereignPolicyViolation: String, Codable, Sendable, Equatable, Hashable {
    case invalidSchemaOrTier = "invalid_schema_or_tier"
    case inheritedExceptionPortsNotCleared = "inherited_exception_ports_not_cleared"
    case environmentNotScrubbedPreMetal = "environment_not_scrubbed_pre_metal"
    case ptDenyAttachNotActive = "pt_deny_attach_not_active"
    case rlimitCoreNotZero = "rlimit_core_not_zero"
    case crashSignalsNotSuppressed = "crash_signals_not_suppressed"
    case debuggerAttached = "debugger_attached"
    case metalDeviceUnverifiedOrWrapped = "metal_device_unverified_or_wrapped"
    case siliconBelowM3Floor = "silicon_below_m3_floor"
    case featDitUnsupported = "feat_dit_unsupported"
    case coordinatorHostNotPinned = "coordinator_host_not_pinned"
    case tlsPinNotFailClosed = "tls_pin_not_fail_closed"
    case coordinatorSignatureNotRequired = "coordinator_signature_not_required"
    case coordinatorSigningKeysEmpty = "coordinator_signing_keys_empty"
    case jwsNotVerifiedBeforeEcdh = "jws_not_verified_before_ecdh"
    case ditGuardDisabled = "dit_guard_disabled"
    case sealedCacheMetadataNotOnly = "sealed_cache_metadata_not_only"
    case prefixCacheNotMemoryOnly = "prefix_cache_not_memory_only"
    case weightManifestNotVerified = "weight_manifest_not_verified"
    case fileBackedMmapNotForbidden = "file_backed_mmap_not_forbidden"
    case localUsageHistoryNotSuppressed = "local_usage_history_not_suppressed"
    case sipNotEnabled = "sip_not_enabled"
    case secureBootUnknown = "secure_boot_unknown"
    case secureBootNotFull = "secure_boot_not_full"
    case hardenedRuntimeNotEnabled = "hardened_runtime_not_enabled"
}

/// Maps `SovereignPolicyViolation` codes to concise, actionable operator
/// remediation instructions (one line per check category, deduplicated).
public enum SovereignRemediation: Sendable {
    public static func line(
        for violation: SovereignPolicyViolation,
        expectedCoordinatorHost: String = "",
        actualCoordinatorHost: String = ""
    ) -> String {
        switch violation {
        case .invalidSchemaOrTier:
            return "Invalid sovereign posture schema or tier; serving standard tier."
        case .sipNotEnabled:
            return "SIP is disabled: restart into Recovery → Terminal → `csrutil enable`."
        case .secureBootUnknown:
            return "Could not read Secure Boot policy (probe timed out); serving standard tier until a re-read succeeds."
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
        case .debuggerAttached:
            return "Debugger attached (P_TRACED): detach the debugger and restart Darkbloom to enable Sovereign tier."
        case .coordinatorHostNotPinned:
            let shown = actualCoordinatorHost.isEmpty ? "custom host" : actualCoordinatorHost
            let expected = expectedCoordinatorHost.isEmpty ? "the official Darkbloom coordinator" : expectedCoordinatorHost
            return "Custom coordinator URL (\(shown)); sovereign TLS pinning requires \(expected). Serving standard tier."
        case .tlsPinNotFailClosed:
            return "A local TLS proxy or root CA is intercepting the coordinator connection. Remove it to enable Sovereign tier."
        case .coordinatorSigningKeysEmpty, .coordinatorSignatureNotRequired, .jwsNotVerifiedBeforeEcdh:
            return "Coordinator request signing is not configured for this environment; serving the standard tier."
        case .inheritedExceptionPortsNotCleared, .environmentNotScrubbedPreMetal,
             .ptDenyAttachNotActive, .rlimitCoreNotZero, .crashSignalsNotSuppressed:
            return "Process startup hardening did not complete cleanly; restart Darkbloom or run `\(BuildEnvironment.current.cliName) doctor`."
        case .ditGuardDisabled:
            return "Constant-time DIT guard is disabled; serving the standard tier."
        case .sealedCacheMetadataNotOnly, .prefixCacheNotMemoryOnly:
            return "Memory-only prefix cache hygiene is inactive; serving the standard tier."
        case .weightManifestNotVerified, .fileBackedMmapNotForbidden:
            return "Disable file-backed mmap weight offload (`DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD`) to enable Sovereign tier."
        case .localUsageHistoryNotSuppressed:
            return "Local usage-history suppression is inactive; serving the standard tier."
        }
    }

    public static func lines(
        for violations: [SovereignPolicyViolation],
        expectedCoordinatorHost: String = "",
        actualCoordinatorHost: String = ""
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for violation in violations {
            let text = line(
                for: violation,
                expectedCoordinatorHost: expectedCoordinatorHost,
                actualCoordinatorHost: actualCoordinatorHost
            )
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
public enum SovereignServingMode: Sendable {
    public static let tierName = "darkbloom-mac-sovereign"
    public static let standardTierName = "standard"
    public static let disableEnvironmentKey = "DARKBLOOM_DISABLE_SOVEREIGN"

    public static func isDisabledByOperator(
        in environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[disableEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else { return false }
        return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
    }

    /// Evaluates every genuinely enforced ZTEP v0 host predicate fail-closed.
    /// Deferred controls (`nonMMapWeightVaultActive`, `idleKVEncryptedActive`,
    /// `gpuKVZeroOnReleaseActive`, `cleartextUsageSuppressedActive`) are reported
    /// honestly as `false` in `SovereignPostureVector` and are NOT required here.
    public static func evaluateViolations(_ policy: SovereignServingPolicy) -> [SovereignPolicyViolation] {
        var violations: [SovereignPolicyViolation] = []

        if policy.debuggerAttached { violations.append(.debuggerAttached) }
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
        if !policy.coordinatorHostPinned {
            violations.append(.coordinatorHostNotPinned)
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
        if !policy.weightManifestVerified {
            violations.append(.weightManifestNotVerified)
        }
        if !policy.fileBackedMMapForbidden {
            violations.append(.fileBackedMmapNotForbidden)
        }
        if !policy.suppressLocalUsageHistory {
            violations.append(.localUsageHistoryNotSuppressed)
        }
        if !policy.sipEnabled {
            violations.append(.sipNotEnabled)
        }
        if policy.secureBootUnknown {
            violations.append(.secureBootUnknown)
        } else if !policy.secureBootFull {
            violations.append(.secureBootNotFull)
        }
        if !policy.hardenedRuntimeEnabled {
            violations.append(.hardenedRuntimeNotEnabled)
        }

        return violations
    }

    public static func enforce(_ policy: SovereignServingPolicy) throws {
        let violations = evaluateViolations(policy)
        if !violations.isEmpty {
            throw SovereignServingError.policyViolations(violations)
        }
    }
}

// MARK: - Sovereign Cleartext Usage Suppression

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
