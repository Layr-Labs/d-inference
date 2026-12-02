import DarkbloomProcessHardening
import Foundation
import Testing
@testable import ProviderCore

@Suite("ZTEP v0 Sovereign Serving Mode")
struct SovereignServingModeTests {
    // MARK: - Pre-Metal Environment Scrubbing (Pure — No Shared Process Mutation)

    @Test func environmentScrubberMatchesAllMetalCaptureAndInjectionVariables() {
        let env: [String: String] = [
            "METAL_CAPTURE_ENABLED": "1",
            "MTL_CAPTURE_ENABLED": "1",
            "MTL_DEBUG_LAYER": "1",
            "MTL_SHADER_VALIDATION": "1",
            "METAL_DEVICE_WRAPPER_TYPE": "1",
            "GT_HOST_URL_MTL": "127.0.0.1:9999",
            "GPUTOOLS_CAPTURE_ENABLED": "1",
            "MTL_CAPTURE_TO_FILE": "/tmp/dump.gputrace",
            "MLX_METAL_DEBUG": "1",
            "SSLKEYLOGFILE": "/tmp/keys.log",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "DYLD_FRAMEWORK_PATH": "/tmp/frameworks",
            "MALLOC_STACK_LOGGING": "1",
            "MallocScribble": "1",
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/provider",
            "DARKBLOOM_DISABLE_SOVEREIGN": "0",
        ]

        let matched = EnvironmentScrubber.matchingVariableNames(in: env)
        for required in [
            "METAL_CAPTURE_ENABLED", "MTL_CAPTURE_ENABLED", "MTL_DEBUG_LAYER",
            "MTL_SHADER_VALIDATION", "METAL_DEVICE_WRAPPER_TYPE", "GT_HOST_URL_MTL",
            "GPUTOOLS_CAPTURE_ENABLED", "MTL_CAPTURE_TO_FILE", "MLX_METAL_DEBUG",
            "SSLKEYLOGFILE", "DYLD_INSERT_LIBRARIES", "DYLD_FRAMEWORK_PATH",
            "MALLOC_STACK_LOGGING", "MallocScribble",
        ] {
            #expect(matched.contains(required), "expected \(required) to be scrubbed")
        }

        // Safe variables are never matched.
        #expect(!matched.contains("PATH"))
        #expect(!matched.contains("HOME"))
        #expect(!matched.contains("DARKBLOOM_DISABLE_SOVEREIGN"))
    }

    // MARK: - Fail-Closed Metal Capture Guard

    @Test func metalCaptureGuardAcceptsAuthenticAGXDevices() throws {
        for className in ["AGXG15CDevice", "AGXG16SDevice", "AGXG17CDevice", "AGXG17XDevice"] {
            let verified = try MetalCaptureGuard.evaluate(
                deviceName: "Apple M5 Max",
                deviceClassName: className,
                supportsGPUTraceDocument: false
            )
            #expect(verified.deviceClassName == className)
            #expect(!verified.supportsGPUTraceDocument)
            #expect(MetalCaptureGuard.isAuthenticNativeAGXClassName(className))
        }
    }

    @Test func metalCaptureGuardRejectsCaptureDebugAndNonAGXDevices() {
        #expect(throws: MetalCaptureGuard.Violation.wrappedOrCapturedDevice(className: "CaptureMTLDevice")) {
            try MetalCaptureGuard.evaluate(
                deviceName: "Apple M5 Max",
                deviceClassName: "CaptureMTLDevice",
                supportsGPUTraceDocument: true
            )
        }
        #expect(throws: MetalCaptureGuard.Violation.wrappedOrCapturedDevice(className: "MTLDebugDevice")) {
            try MetalCaptureGuard.evaluate(
                deviceName: "Apple M5 Max",
                deviceClassName: "MTLDebugDevice",
                supportsGPUTraceDocument: false
            )
        }
        #expect(throws: MetalCaptureGuard.Violation.gpuTraceDocumentSupported(className: "AGXG17CDevice")) {
            try MetalCaptureGuard.evaluate(
                deviceName: "Apple M5 Max",
                deviceClassName: "AGXG17CDevice",
                supportsGPUTraceDocument: true
            )
        }
        #expect(throws: MetalCaptureGuard.Violation.nonNativeDeviceClass(className: "PGDevice")) {
            try MetalCaptureGuard.evaluate(
                deviceName: "Virtual GPU",
                deviceClassName: "PGDevice",
                supportsGPUTraceDocument: false
            )
        }
    }

    // MARK: - Unified Process Hardening (Fail-Closed Defaults)

    @Test func processStartupHardeningOutcomeDefaultsFailClosedForSovereign() {
        // Default base launch Outcome is clean for standard serving, but
        // fail-closed (false) for sovereign-only fields until applySovereign() runs.
        let base = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true
        )
        #expect(base.isClean)
        #expect(!base.environmentScrubbed)
        #expect(!base.antiDebugEnabled)
        #expect(!base.coreDumpsDisabled)
        #expect(!base.crashSignalsSuppressed)
        #expect(!base.isSovereignClean)
        #expect(throws: ProcessStartupHardening.Refusal.sovereignHardeningIncomplete(missing: [
            "environment_scrub", "pt_deny_attach", "rlimit_core_zero", "crash_signal_suppression",
        ])) {
            try ProcessStartupHardening.requireSovereignClean(base)
        }

        let full = Self.makeHardenedOutcome()
        #expect(full.isSovereignClean)
        #expect(throws: Never.self) {
            try ProcessStartupHardening.requireSovereignClean(full)
        }
    }

    // MARK: - Apple Silicon Generation Floor (M3+ + FEAT_DIT)

    @Test func siliconFloorAcceptsM3M4M5WithDIT() {
        for (model, brand, expectedGen) in [
            ("Mac15,9", "Apple M3 Max", AppleSiliconGeneration.m3),
            ("Mac16,5", "Apple M4 Max", AppleSiliconGeneration.m4),
            ("Mac17,7", "Apple M5 Max", AppleSiliconGeneration.m5),
        ] {
            let result = AppleSiliconFloorEvaluator.evaluate(
                hardwareModel: model,
                cpuBrandString: brand,
                featDITSupported: true,
                mieHardwareSupported: expectedGen == .m5
            )
            #expect(result.generation == expectedGen)
            #expect(result.isSovereignEligible)
            #expect(result.refusalReason == nil)
        }
    }

    @Test func siliconFloorRejectsM1M2UnknownMissingDITAndSpoofedMismatch() {
        let m1 = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "MacBookPro18,2", cpuBrandString: "Apple M1 Max", featDITSupported: true)
        #expect(m1.generation == .m1)
        #expect(!m1.isSovereignEligible)

        let m2 = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac14,14", cpuBrandString: "Apple M2 Ultra", featDITSupported: true)
        #expect(m2.generation == .m2)
        #expect(!m2.isSovereignEligible)

        let unknown = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "MacPro7,1", cpuBrandString: "Intel(R) Xeon(R)", featDITSupported: false)
        #expect(unknown.generation == .unknown)
        #expect(!unknown.isSovereignEligible)

        let noDIT = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac17,7", cpuBrandString: "Apple M5 Max", featDITSupported: false)
        #expect(!noDIT.isSovereignEligible)

        // Spoofed/mismatched model vs brand takes conservative minimum (M2) -> rejected.
        let spoofed = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac14,6", cpuBrandString: "Apple M5 Max", featDITSupported: true)
        #expect(spoofed.generation == .m2)
        #expect(!spoofed.isSovereignEligible)
    }

    // MARK: - Zero-Setup Auto-Activation & Actionable Remediation

    @Test func sovereignActivationAutoActivatesOnCompliantM3PlusMacWithoutEnvVars() {
        let applyCounter = LockedCounter()
        let probes = Self.makeProbes(
            environment: [:],
            onApplySovereign: { applyCounter.increment() }
        )
        let result = SovereignActivation.evaluate(probes: probes, applyHardeningIfEligible: true)
        #expect(result.active)
        #expect(result.tier == "darkbloom-mac-sovereign")
        #expect(!result.disabledByOperator)
        #expect(result.violations.isEmpty)
        #expect(result.remediationLines.isEmpty)
        #expect(applyCounter.value == 1)
        #expect(result.postureVector.isAdmissibleForSovereignTier)
    }

    @Test func sovereignActivationPreflightNeverMutatesProcessHardening() {
        let applyCounter = LockedCounter()
        let probes = Self.makeProbes(
            environment: [:],
            onApplySovereign: { applyCounter.increment() }
        )
        let result = SovereignActivation.evaluatePreflight(probes: probes)
        #expect(result.active)
        #expect(result.tier == "darkbloom-mac-sovereign")
        #expect(applyCounter.value == 0, "doctor preflight must never call PT_DENY_ATTACH or install _exit handlers")
    }

    @Test func sovereignActivationRespectsDevEscapeHatchWithoutArmingHardening() {
        let applyCounter = LockedCounter()
        let probes = Self.makeProbes(
            environment: ["DARKBLOOM_DISABLE_SOVEREIGN": "1"],
            onApplySovereign: { applyCounter.increment() }
        )
        let result = SovereignActivation.evaluate(probes: probes, applyHardeningIfEligible: true)
        #expect(!result.active)
        #expect(result.tier == "standard")
        #expect(result.disabledByOperator)
        #expect(applyCounter.value == 0)
        #expect(!result.remediationLines.isEmpty)
    }

    @Test func sovereignActivationFallsBackToStandardWithActionableRemediationOnFailures() {
        let applyCounter = LockedCounter()
        let probes = Self.makeProbes(
            environment: [:],
            onApplySovereign: { applyCounter.increment() },
            metalDevice: nil,
            silicon: AppleSiliconFloorEvaluator.evaluate(
                hardwareModel: "Mac14,14", cpuBrandString: "Apple M2 Ultra", featDITSupported: true),
            sipEnabled: false,
            secureBootFull: false,
            hardenedRuntimeEnabled: false
        )
        let result = SovereignActivation.evaluate(probes: probes, applyHardeningIfEligible: true)
        #expect(!result.active)
        #expect(result.tier == "standard")
        #expect(applyCounter.value == 0, "failing preflight must NEVER arm sovereign crash suppression")
        #expect(result.violations.contains(.sipNotEnabled))
        #expect(result.violations.contains(.secureBootNotFull))
        #expect(result.violations.contains(.siliconBelowM3Floor))
        #expect(result.violations.contains(.metalDeviceUnverifiedOrWrapped))
        #expect(result.violations.contains(.hardenedRuntimeNotEnabled))
        #expect(result.remediationLines.contains { $0.contains("csrutil enable") })
        #expect(result.remediationLines.contains { $0.contains("Startup Security Utility") })
        #expect(result.remediationLines.contains { $0.contains("Apple M3 or newer") })
        #expect(result.remediationLines.contains { $0.contains("METAL_CAPTURE_ENABLED") })
        #expect(result.remediationLines.contains { $0.contains("official Darkbloom installer") })
    }

    @Test func sovereignActivationRefusesStagingWhenSigningKeysAreEmpty() {
        let applyCounter = LockedCounter()
        let probes = Self.makeProbes(
            environment: [:],
            onApplySovereign: { applyCounter.increment() },
            requestVerifier: CoordinatorRequestVerifier.sovereignPinned(for: .staging)
        )
        let result = SovereignActivation.evaluate(probes: probes, applyHardeningIfEligible: true)
        #expect(!result.active)
        #expect(result.tier == "standard")
        #expect(applyCounter.value == 0)
        #expect(result.violations.contains(.coordinatorSigningKeysEmpty))
    }

    // MARK: - GoFetch PSTATE.DIT Wrapper

    @Test func dataIndependentTimingWrapperExecutesNestedAndPropagatesErrors() {
        struct SampleError: Error, Equatable {}

        let sum = withDataIndependentTiming {
            withDataIndependentTiming { 21 + 21 }
        }
        #expect(sum == 42)
        #expect(throws: SampleError()) {
            try withDataIndependentTiming { () -> Int in throw SampleError() }
        }
    }

    // MARK: - Fail-Closed Policy & Synchronous TLS Pinning

    @Test func sovereignPolicyGateEnforcesEveryPredicateFailClosed() throws {
        let base = Self.makePassingPolicy()
        #expect(SovereignServingMode.evaluateViolations(base).isEmpty)
        try SovereignServingMode.enforce(base)

        var warnPin = base
        warnPin.tlsServerPinMode = .warnOnly
        #expect(SovereignServingMode.evaluateViolations(warnPin).contains(.tlsPinNotFailClosed))

        var noSig = base
        noSig.requireCoordinatorSignature = false
        #expect(SovereignServingMode.evaluateViolations(noSig).contains(.coordinatorSignatureNotRequired))

        var dualCache = base
        dualCache.sealedCacheMetadataMode = .dual
        #expect(SovereignServingMode.evaluateViolations(dualCache).contains(.sealedCacheMetadataNotOnly))

        var ssdCache = base
        ssdCache.prefixCacheMode = .ssdAllowed
        #expect(SovereignServingMode.evaluateViolations(ssdCache).contains(.prefixCacheNotMemoryOnly))

        var noCoalesce = base
        noCoalesce.whisperLeakConfig = WhisperLeakConfig(
            enabled: true, bucketSizeBytes: 256, tickCoalescingEnabled: false, tickIntervalMilliseconds: 0)
        #expect(SovereignServingMode.evaluateViolations(noCoalesce).contains(.whisperLeakTickCoalescingDisabled))
    }

    @Test func coordinatorServerPinSyncCheckRejectsLocalMITMRootBeforeRegistrationBytes() throws {
        let prodPin = CoordinatorServerPin.pin(for: .prod)
        let evalDate = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!

        let ok = CoordinatorServerPin.verifyTrustSync(
            url: CoordinatorServerPinTests.coordinator,
            presented: CoordinatorServerPinTests.servedChain,
            pin: prodPin,
            at: evalDate
        )
        #expect(ok.accepted)
        #expect(ok.differences.isEmpty)

        // Local added Root CA leaf is rejected synchronously inside handshake verification.
        let mitm = CoordinatorServerPin.verifyTrustSync(
            url: CoordinatorServerPinTests.coordinator,
            presented: [CoordinatorServerPinTests.localLeaf],
            pin: prodPin,
            at: evalDate
        )
        #expect(!mitm.accepted)
        #expect(mitm.differences.contains(.certificateKey))

        let wrongHost = CoordinatorServerPin.verifyTrustSync(
            url: URL(string: "wss://mitm.local/ws/provider")!,
            presented: CoordinatorServerPinTests.servedChain,
            pin: prodPin,
            at: evalDate
        )
        #expect(!wrongHost.accepted)
        #expect(wrongHost.differences.contains(.host))
    }

    @Test func sovereignUsageSanitizerPreservesBillingUntilCoordinatorSettlesFromEncryptedUsage() {
        let original = UsageInfo(promptTokens: 512, completionTokens: 128, reasoningTokens: 32, cachedTokens: 256)

        // Non-sovereign is 100% unchanged.
        #expect(SovereignUsageSanitizer.wireCleartextUsage(original, sovereignTier: false) == original)
        #expect(SovereignUsageSanitizer.shouldWriteLocalUsageHistory(sovereignTier: false))

        // Sovereign tier with coordinator NOT yet settling from encrypted_usage keeps billing intact.
        #expect(SovereignUsageSanitizer.wireCleartextUsage(
            original,
            sovereignTier: true,
            encryptedUsagePresent: true,
            coordinatorSettlesFromEncryptedUsage: false
        ) == original)

        // Sovereign tier with encrypted_usage settlement enabled zeroes cleartext usage and skips local history.
        let stripped = SovereignUsageSanitizer.wireCleartextUsage(
            original,
            sovereignTier: true,
            encryptedUsagePresent: true,
            coordinatorSettlesFromEncryptedUsage: true
        )
        #expect(stripped.promptTokens == 0)
        #expect(stripped.completionTokens == 0)
        #expect(stripped.cachedTokens == nil)
        #expect(!SovereignUsageSanitizer.shouldWriteLocalUsageHistory(sovereignTier: true))
    }

    // MARK: - Fixture Helpers

    static func makeHardenedOutcome() -> ProcessStartupHardening.Outcome {
        ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true,
            environmentScrubbed: true,
            scrubbedEnvironmentKeys: [],
            antiDebugEnabled: true,
            antiDebugErrno: 0,
            coreDumpsDisabled: true,
            crashSignalsSuppressed: true,
            altStackInstalled: true
        )
    }

    static func makePassingPolicy() -> SovereignServingPolicy {
        let metal = MetalCaptureGuard.VerifiedDevice(
            deviceName: "Apple M5 Max",
            deviceClassName: "AGXG17CDevice",
            supportsGPUTraceDocument: false
        )
        let silicon = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac17,7",
            cpuBrandString: "Apple M5 Max",
            featDITSupported: true,
            mieHardwareSupported: true
        )
        return SovereignServingPolicy(
            startupHardening: makeHardenedOutcome(),
            metalDevice: metal,
            siliconAssessment: silicon,
            tlsServerPinMode: .failClosed,
            requireCoordinatorSignature: true,
            pinnedSigningKeyCount: 1,
            jwsVerifiedBeforeECDH: true,
            ditGuardEnabled: true,
            sealedCacheMetadataMode: .only,
            prefixCacheMode: .memoryOnly,
            idleKVEncryptionEnabled: true,
            gpuKVZeroOnRelease: true,
            weightLoadingMode: .authenticatedAnonymousMemory,
            fileBackedMMapForbidden: true,
            whisperLeakConfig: .sovereignDefault,
            suppressCleartextUsage: true,
            suppressLocalUsageHistory: true,
            sipEnabled: true,
            secureBootFull: true,
            hardenedRuntimeEnabled: true
        )
    }

    static func makeProbes(
        environment: [String: String],
        onApplySovereign: @escaping @Sendable () -> Void,
        metalDevice: MetalCaptureGuard.VerifiedDevice? = MetalCaptureGuard.VerifiedDevice(
            deviceName: "Apple M5 Max", deviceClassName: "AGXG17CDevice", supportsGPUTraceDocument: false),
        silicon: SiliconGenerationAssessment = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac17,7", cpuBrandString: "Apple M5 Max", featDITSupported: true, mieHardwareSupported: true),
        sipEnabled: Bool = true,
        secureBootFull: Bool = true,
        hardenedRuntimeEnabled: Bool = true,
        requestVerifier: CoordinatorRequestVerifier = CoordinatorRequestVerifier.sovereignPinned(for: .prod)
    ) -> SovereignActivation.Probes {
        let baseOutcome = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true,
            environmentScrubbed: true,
            scrubbedEnvironmentKeys: []
        )
        return SovereignActivation.Probes(
            environment: { environment },
            startupOutcome: { baseOutcome },
            applySovereignHardening: {
                onApplySovereign()
                return Self.makeHardenedOutcome()
            },
            probeMetalDevice: { metalDevice },
            detectSilicon: { silicon },
            sipEnabled: { sipEnabled },
            secureBootFull: { secureBootFull },
            hardenedRuntimeEnabled: { hardenedRuntimeEnabled },
            requestVerifier: { requestVerifier },
            localOSBuild: { "26A428" },
            now: { Date(timeIntervalSince1970: 1_796_190_000) }
        )
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
