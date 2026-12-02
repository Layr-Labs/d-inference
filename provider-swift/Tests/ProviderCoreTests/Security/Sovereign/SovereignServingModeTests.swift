#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import DarkbloomProcessHardening
import Foundation
import XCTest
@testable import ProviderCore

final class SovereignServingModeTests: XCTestCase {
    // MARK: - Pre-Metal Environment Scrubbing

    func testEnvironmentScrubberMatchesAllMetalCaptureAndInjectionVariables() {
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
            "DARKBLOOM_SOVEREIGN_SERVING_MODE": "1",
        ]

        let matched = EnvironmentScrubber.matchingVariableNames(in: env)
        XCTAssertTrue(matched.contains("METAL_CAPTURE_ENABLED"))
        XCTAssertTrue(matched.contains("MTL_CAPTURE_ENABLED"))
        XCTAssertTrue(matched.contains("MTL_DEBUG_LAYER"))
        XCTAssertTrue(matched.contains("MTL_SHADER_VALIDATION"))
        XCTAssertTrue(matched.contains("METAL_DEVICE_WRAPPER_TYPE"))
        XCTAssertTrue(matched.contains("GT_HOST_URL_MTL"))
        XCTAssertTrue(matched.contains("GPUTOOLS_CAPTURE_ENABLED"))
        XCTAssertTrue(matched.contains("MTL_CAPTURE_TO_FILE"))
        XCTAssertTrue(matched.contains("MLX_METAL_DEBUG"))
        XCTAssertTrue(matched.contains("SSLKEYLOGFILE"))
        XCTAssertTrue(matched.contains("DYLD_INSERT_LIBRARIES"))
        XCTAssertTrue(matched.contains("DYLD_FRAMEWORK_PATH"))
        XCTAssertTrue(matched.contains("MALLOC_STACK_LOGGING"))
        XCTAssertTrue(matched.contains("MallocScribble"))

        // Safe variables are never touched.
        XCTAssertFalse(matched.contains("PATH"))
        XCTAssertFalse(matched.contains("HOME"))
        XCTAssertFalse(matched.contains("DARKBLOOM_SOVEREIGN_SERVING_MODE"))
    }

    func testStartupEnvironmentScrubberUnsetsLiveProcessVariables() {
        setenv("METAL_CAPTURE_ENABLED", "1", 1)
        setenv("MTL_CAPTURE_ENABLED", "1", 1)
        setenv("SSLKEYLOGFILE", "/tmp/test-ssl.log", 1)
        setenv("MALLOC_TEST_PROBE", "1", 1)
        defer {
            unsetenv("METAL_CAPTURE_ENABLED")
            unsetenv("MTL_CAPTURE_ENABLED")
            unsetenv("SSLKEYLOGFILE")
            unsetenv("MALLOC_TEST_PROBE")
        }

        let scrubbed = StartupEnvironmentScrubber.scrubAll()
        XCTAssertTrue(scrubbed.contains("METAL_CAPTURE_ENABLED"))
        XCTAssertTrue(scrubbed.contains("MTL_CAPTURE_ENABLED"))
        XCTAssertTrue(scrubbed.contains("SSLKEYLOGFILE"))
        XCTAssertTrue(scrubbed.contains("MALLOC_TEST_PROBE"))

        XCTAssertNil(getenv("METAL_CAPTURE_ENABLED"))
        XCTAssertNil(getenv("MTL_CAPTURE_ENABLED"))
        XCTAssertNil(getenv("SSLKEYLOGFILE"))
        XCTAssertNil(getenv("MALLOC_TEST_PROBE"))
    }

    // MARK: - Fail-Closed Metal Capture Guard

    func testMetalCaptureGuardAcceptsAuthenticAGXDevices() throws {
        for className in ["AGXG15CDevice", "AGXG16SDevice", "AGXG17CDevice", "AGXG17XDevice"] {
            let verified = try MetalCaptureGuard.evaluate(
                deviceName: "Apple M5 Max",
                deviceClassName: className,
                supportsGPUTraceDocument: false
            )
            XCTAssertEqual(verified.deviceClassName, className)
            XCTAssertFalse(verified.supportsGPUTraceDocument)
        }
    }

    func testMetalCaptureGuardRejectsCaptureDebugAndNonAGXDevices() {
        XCTAssertThrowsError(try MetalCaptureGuard.evaluate(
            deviceName: "Apple M5 Max",
            deviceClassName: "CaptureMTLDevice",
            supportsGPUTraceDocument: true
        )) { error in
            XCTAssertEqual(error as? MetalCaptureGuard.Violation, .wrappedOrCapturedDevice(className: "CaptureMTLDevice"))
        }

        XCTAssertThrowsError(try MetalCaptureGuard.evaluate(
            deviceName: "Apple M5 Max",
            deviceClassName: "MTLDebugDevice",
            supportsGPUTraceDocument: false
        )) { error in
            XCTAssertEqual(error as? MetalCaptureGuard.Violation, .wrappedOrCapturedDevice(className: "MTLDebugDevice"))
        }

        XCTAssertThrowsError(try MetalCaptureGuard.evaluate(
            deviceName: "Apple M5 Max",
            deviceClassName: "AGXG17CDevice",
            supportsGPUTraceDocument: true
        )) { error in
            XCTAssertEqual(error as? MetalCaptureGuard.Violation, .gpuTraceDocumentSupported(className: "AGXG17CDevice"))
        }

        XCTAssertThrowsError(try MetalCaptureGuard.evaluate(
            deviceName: "Virtual GPU",
            deviceClassName: "PGDevice",
            supportsGPUTraceDocument: false
        )) { error in
            XCTAssertEqual(error as? MetalCaptureGuard.Violation, .nonNativeDeviceClass(className: "PGDevice"))
        }
    }

    // MARK: - Unified Process & Signal Hardening Gate

    func testProcessStartupHardeningSovereignGateRequiresEveryControl() throws {
        let clean = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true,
            environmentScrubbed: true,
            scrubbedEnvironmentKeys: ["METAL_CAPTURE_ENABLED"],
            antiDebugEnabled: true,
            coreDumpsDisabled: true,
            crashSignalsSuppressed: true
        )
        XCTAssertTrue(clean.isSovereignClean)
        XCTAssertNoThrow(try ProcessStartupHardening.requireSovereignClean(clean))

        let missingCrashSignals = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true,
            environmentScrubbed: true,
            antiDebugEnabled: true,
            coreDumpsDisabled: true,
            crashSignalsSuppressed: false
        )
        XCTAssertFalse(missingCrashSignals.isSovereignClean)
        XCTAssertThrowsError(try ProcessStartupHardening.requireSovereignClean(missingCrashSignals)) { error in
            XCTAssertEqual(
                error as? ProcessStartupHardening.Refusal,
                .sovereignHardeningIncomplete(missing: ["crash_signal_suppression"])
            )
        }

        let missingAntiDebugAndCore = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true,
            environmentScrubbed: false,
            antiDebugEnabled: false,
            coreDumpsDisabled: false,
            crashSignalsSuppressed: true
        )
        XCTAssertThrowsError(try ProcessStartupHardening.requireSovereignClean(missingAntiDebugAndCore)) { error in
            XCTAssertEqual(
                error as? ProcessStartupHardening.Refusal,
                .sovereignHardeningIncomplete(missing: ["environment_scrub", "pt_deny_attach", "rlimit_core_zero"])
            )
        }
    }

    // MARK: - Apple Silicon Generation Floor (M3+ + FEAT_DIT)

    func testSiliconFloorAcceptsM3M4M5WithDIT() {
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
            XCTAssertEqual(result.generation, expectedGen)
            XCTAssertTrue(result.isSovereignEligible)
            XCTAssertNil(result.refusalReason)
        }
    }

    func testSiliconFloorRejectsM1M2UnknownAndMissingDIT() {
        // M1 rejected (LeftoverLocals + GoFetch DMP + PPL)
        let m1 = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "MacBookPro18,2",
            cpuBrandString: "Apple M1 Max",
            featDITSupported: true
        )
        XCTAssertEqual(m1.generation, .m1)
        XCTAssertFalse(m1.isSovereignEligible)

        // M2 rejected (LeftoverLocals + GoFetch DMP ignores DIT)
        let m2 = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac14,14",
            cpuBrandString: "Apple M2 Ultra",
            featDITSupported: true
        )
        XCTAssertEqual(m2.generation, .m2)
        XCTAssertFalse(m2.isSovereignEligible)

        // Unknown / Intel rejected fail-closed
        let unknown = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "MacPro7,1",
            cpuBrandString: "Intel(R) Xeon(R) W-3275M",
            featDITSupported: false
        )
        XCTAssertEqual(unknown.generation, .unknown)
        XCTAssertFalse(unknown.isSovereignEligible)

        // M5 without FEAT_DIT rejected fail-closed
        let noDIT = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac17,7",
            cpuBrandString: "Apple M5 Max",
            featDITSupported: false
        )
        XCTAssertFalse(noDIT.isSovereignEligible)

        // Spoofed/mismatched model vs brand takes conservative minimum (M2) -> rejected!
        let spoofed = AppleSiliconFloorEvaluator.evaluate(
            hardwareModel: "Mac14,6",
            cpuBrandString: "Apple M5 Max",
            featDITSupported: true
        )
        XCTAssertEqual(spoofed.generation, .m2)
        XCTAssertFalse(spoofed.isSovereignEligible)
    }

    // MARK: - GoFetch PSTATE.DIT Wrapper

    func testDataIndependentTimingWrapperExecutesNestedAndPropagatesErrors() throws {
        struct SampleError: Error, Equatable {}

        let sum = withDataIndependentTiming {
            withDataIndependentTiming {
                21 + 21
            }
        }
        XCTAssertEqual(sum, 42)

        XCTAssertThrowsError(try withDataIndependentTiming { () -> Int in
            throw SampleError()
        }) { error in
            XCTAssertEqual(error as? SampleError, SampleError())
        }
    }

    // MARK: - Fail-Closed Sovereign Policy Enforcement

    func testSovereignPolicyGateEnforcesEveryPredicateFailClosed() throws {
        let base = Self.makePassingPolicy()
        XCTAssertEqual(SovereignServingMode.evaluateViolations(base), [])
        XCTAssertNoThrow(try SovereignServingMode.enforce(base))

        // Warn-only TLS pin must fail closed.
        var warnPin = base
        warnPin.tlsServerPinMode = .warnOnly
        XCTAssertTrue(SovereignServingMode.evaluateViolations(warnPin).contains(.tlsPinNotFailClosed))

        // Unsigned requests must fail closed.
        var noSig = base
        noSig.requireCoordinatorSignature = false
        XCTAssertTrue(SovereignServingMode.evaluateViolations(noSig).contains(.coordinatorSignatureNotRequired))

        // Cleartext cache_scope (`SealedCacheMetadata != only`) must fail closed.
        var dualCache = base
        dualCache.sealedCacheMetadataMode = .dual
        XCTAssertTrue(SovereignServingMode.evaluateViolations(dualCache).contains(.sealedCacheMetadataNotOnly))

        // SSD prefix cache must fail closed.
        var ssdCache = base
        ssdCache.prefixCacheMode = .ssdAllowed
        XCTAssertTrue(SovereignServingMode.evaluateViolations(ssdCache).contains(.prefixCacheNotMemoryOnly))

        // Disabled Whisper Leak 25 ms tick coalescing must fail closed (Opus 5.5 sharpening).
        var noCoalesce = base
        noCoalesce.whisperLeakConfig = WhisperLeakConfig(
            enabled: true,
            bucketSizeBytes: 256,
            tickCoalescingEnabled: false,
            tickIntervalMilliseconds: 0
        )
        XCTAssertTrue(SovereignServingMode.evaluateViolations(noCoalesce).contains(.whisperLeakTickCoalescingDisabled))

        // Cleartext usage or local usage-history writes must fail closed.
        var leakyUsage = base
        leakyUsage.suppressCleartextUsage = false
        leakyUsage.suppressLocalUsageHistory = false
        let usageViolations = SovereignServingMode.evaluateViolations(leakyUsage)
        XCTAssertTrue(usageViolations.contains(.cleartextUsageNotSuppressed))
        XCTAssertTrue(usageViolations.contains(.localUsageHistoryNotSuppressed))

        // File-backed mmap weight path must fail closed.
        var mmapWeights = base
        mmapWeights.weightLoadingMode = .legacyFileBacked
        mmapWeights.fileBackedMMapForbidden = false
        let weightViolations = SovereignServingMode.evaluateViolations(mmapWeights)
        XCTAssertTrue(weightViolations.contains(.weightVaultNotAuthenticatedAnonymous))
        XCTAssertTrue(weightViolations.contains(.fileBackedMmapNotForbidden))
    }

    func testSovereignUsageSanitizerSuppressesOnlyInSovereignTier() {
        let original = UsageInfo(
            promptTokens: 512,
            completionTokens: 128,
            reasoningTokens: 32,
            cacheOutcome: .hit,
            cacheTier: .memory,
            cachedTokens: 256,
            prefillTokensSaved: 256,
            cacheStageMs: 1.5
        )

        // Non-sovereign serving is 100% unchanged.
        XCTAssertEqual(SovereignUsageSanitizer.wireCleartextUsage(original, sovereignTier: false), original)
        XCTAssertTrue(SovereignUsageSanitizer.shouldWriteLocalUsageHistory(sovereignTier: false))

        // Sovereign tier strips all cleartext counts & suppresses ~/.darkbloom/usage-history.json.
        let sanitized = SovereignUsageSanitizer.wireCleartextUsage(original, sovereignTier: true)
        XCTAssertEqual(sanitized.promptTokens, 0)
        XCTAssertEqual(sanitized.completionTokens, 0)
        XCTAssertEqual(sanitized.reasoningTokens, 0)
        XCTAssertNil(sanitized.cachedTokens)
        XCTAssertNil(sanitized.cacheOutcome)
        XCTAssertFalse(SovereignUsageSanitizer.shouldWriteLocalUsageHistory(sovereignTier: true))
    }

    func testCoordinatorServerPinVerifyFailClosedRejectsLocalMITMRoot() throws {
        let prodPin = CoordinatorServerPin.pin(for: .prod)
        let evalDate = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!

        // Legitimate served chain passes fail-closed check.
        XCTAssertNoThrow(try CoordinatorServerPin.verifyFailClosed(
            url: CoordinatorServerPinTests.coordinator,
            presented: CoordinatorServerPinTests.servedChain,
            pin: prodPin,
            at: evalDate
        ))

        // Local added Root CA leaf fails closed (MITM blocked).
        XCTAssertThrowsError(try CoordinatorServerPin.verifyFailClosed(
            url: CoordinatorServerPinTests.coordinator,
            presented: [CoordinatorServerPinTests.localLeaf],
            pin: prodPin,
            at: evalDate
        )) { error in
            guard let mismatch = error as? CoordinatorServerPin.PinMismatchError else {
                XCTFail("Expected PinMismatchError, got \(error)")
                return
            }
            XCTAssertTrue(mismatch.differences.contains(.certificateKey))
        }

        // Wrong host fails closed.
        XCTAssertThrowsError(try CoordinatorServerPin.verifyFailClosed(
            url: URL(string: "wss://mitm.local/ws/provider")!,
            presented: CoordinatorServerPinTests.servedChain,
            pin: prodPin,
            at: evalDate
        )) { error in
            guard let mismatch = error as? CoordinatorServerPin.PinMismatchError else {
                XCTFail("Expected PinMismatchError, got \(error)")
                return
            }
            XCTAssertTrue(mismatch.differences.contains(.host))
        }
    }

    func testSovereignRequestSigningKeysRequireSignaturesInProdAndDev() {
        XCTAssertTrue(CoordinatorRequestSigningKeys.sovereignPin(for: .prod).requireSignature)
        XCTAssertTrue(CoordinatorRequestSigningKeys.sovereignPin(for: .dev).requireSignature)
        XCTAssertTrue(CoordinatorRequestVerifier.sovereignPinned(for: .prod).requireSignature)
        XCTAssertTrue(CoordinatorRequestVerifier.sovereignPinned(for: .dev).requireSignature)
        // Non-sovereign defaults remain backward-compatible.
        XCTAssertFalse(CoordinatorRequestSigningKeys.pin(for: .prod).requireSignature)
        XCTAssertFalse(CoordinatorRequestSigningKeys.pin(for: .dev).requireSignature)
    }

    // MARK: - Fixture Helper

    static func makePassingPolicy() -> SovereignServingPolicy {
        let hardening = ProcessStartupHardening.Outcome(
            inherited: .init(task: 0, thread: 0),
            remaining: .init(task: 0, thread: 0),
            removalAccepted: true,
            environmentScrubbed: true,
            scrubbedEnvironmentKeys: [],
            antiDebugEnabled: true,
            coreDumpsDisabled: true,
            crashSignalsSuppressed: true
        )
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
            startupHardening: hardening,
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
}
