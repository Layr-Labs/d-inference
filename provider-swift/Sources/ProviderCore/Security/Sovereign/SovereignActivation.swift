import DarkbloomProcessHardening
import Foundation

/// Outcome of evaluating (and optionally arming) ZTEP v0 Sovereign Serving Mode.
///
/// Auto-activates on every compliant Apple M3+ Mac with zero user setup. When
/// any preflight predicate fails (e.g. M1/M2, SIP off, Secure Boot not Full,
/// Metal capture wrapper active, missing Hardened Runtime, or empty signing keys),
/// falls back cleanly to `"standard"` tier with one concise, actionable
/// remediation line per failed check.
public struct SovereignActivationResult: Sendable, Equatable {
    public let active: Bool
    public let tier: String
    public let disabledByOperator: Bool
    public let policy: SovereignServingPolicy
    public let violations: [SovereignPolicyViolation]
    public let remediationLines: [String]
    public let postureVector: SovereignPostureVector

    public init(
        active: Bool,
        tier: String,
        disabledByOperator: Bool,
        policy: SovereignServingPolicy,
        violations: [SovereignPolicyViolation],
        remediationLines: [String],
        postureVector: SovereignPostureVector
    ) {
        self.active = active
        self.tier = tier
        self.disabledByOperator = disabledByOperator
        self.policy = policy
        self.violations = violations
        self.remediationLines = remediationLines
        self.postureVector = postureVector
    }
}

/// Live ZTEP v0 Sovereign Serving Mode activation and preflight evaluator.
public enum SovereignActivation: Sendable {
    /// Injectable probes for deterministic unit testing without mutating the
    /// shared test process's signal handlers or `ptrace` state.
    public struct Probes: Sendable {
        public let environment: @Sendable () -> [String: String]
        public let startupOutcome: @Sendable () -> ProcessStartupHardening.Outcome?
        public let applySovereignHardening: @Sendable () -> ProcessStartupHardening.Outcome
        public let probeMetalDevice: @Sendable () -> MetalCaptureGuard.VerifiedDevice?
        public let detectSilicon: @Sendable () -> SiliconGenerationAssessment
        public let sipEnabled: @Sendable () -> Bool
        public let secureBootFull: @Sendable () -> Bool
        public let hardenedRuntimeEnabled: @Sendable () -> Bool
        public let requestVerifier: @Sendable () -> CoordinatorRequestVerifier
        public let localOSBuild: @Sendable () -> String?
        public let now: @Sendable () -> Date

        public init(
            environment: @escaping @Sendable () -> [String: String],
            startupOutcome: @escaping @Sendable () -> ProcessStartupHardening.Outcome?,
            applySovereignHardening: @escaping @Sendable () -> ProcessStartupHardening.Outcome,
            probeMetalDevice: @escaping @Sendable () -> MetalCaptureGuard.VerifiedDevice?,
            detectSilicon: @escaping @Sendable () -> SiliconGenerationAssessment,
            sipEnabled: @escaping @Sendable () -> Bool,
            secureBootFull: @escaping @Sendable () -> Bool,
            hardenedRuntimeEnabled: @escaping @Sendable () -> Bool,
            requestVerifier: @escaping @Sendable () -> CoordinatorRequestVerifier,
            localOSBuild: @escaping @Sendable () -> String?,
            now: @escaping @Sendable () -> Date = Date.init
        ) {
            self.environment = environment
            self.startupOutcome = startupOutcome
            self.applySovereignHardening = applySovereignHardening
            self.probeMetalDevice = probeMetalDevice
            self.detectSilicon = detectSilicon
            self.sipEnabled = sipEnabled
            self.secureBootFull = secureBootFull
            self.hardenedRuntimeEnabled = hardenedRuntimeEnabled
            self.requestVerifier = requestVerifier
            self.localOSBuild = localOSBuild
            self.now = now
        }

        public static func live(
            bootSecurity: BootSecuritySnapshot,
            buildEnvironment: BuildEnvironment = .current
        ) -> Probes {
            Probes(
                environment: { ProcessInfo.processInfo.environment },
                startupOutcome: { ProcessStartupHardening.outcome },
                applySovereignHardening: { ProcessStartupHardening.applySovereign() },
                probeMetalDevice: { try? MetalCaptureGuard.verifyNativeMetalDevice() },
                detectSilicon: { AppleSiliconFloorEvaluator.detectLive() },
                sipEnabled: { bootSecurity.sipAtDefault },
                secureBootFull: { bootSecurity.secureBoot == .full },
                hardenedRuntimeEnabled: { checkHardenedRuntimeEnabled() },
                requestVerifier: { CoordinatorRequestVerifier.sovereignPinned(for: buildEnvironment) },
                localOSBuild: { AppleSiliconFloorEvaluator.localOSBuild() },
                now: Date.init
            )
        }
    }

    /// Read-only preflight check suitable for `darkbloom doctor` (never calls
    /// `PT_DENY_ATTACH`, `RLIMIT_CORE=0`, or `_exit` crash suppression).
    public static func evaluatePreflight(probes: Probes) -> SovereignActivationResult {
        evaluate(probes: probes, applyHardeningIfEligible: false)
    }

    /// Live activation called from `StartCommand+Modes` BEFORE any Metal/MLX
    /// model initialization or `PanicHook.install()`.
    ///
    /// Auto-activates on every compliant M3+ Mac unless `DARKBLOOM_DISABLE_SOVEREIGN=1`
    /// is explicitly set. Only applies `ProcessStartupHardening.applySovereign()`
    /// when preflight passes, keeping non-sovereign runs 100% untouched.
    public static func activateForServing(
        bootSecurity: BootSecuritySnapshot,
        buildEnvironment: BuildEnvironment = .current
    ) -> SovereignActivationResult {
        evaluate(
            probes: .live(bootSecurity: bootSecurity, buildEnvironment: buildEnvironment),
            applyHardeningIfEligible: true
        )
    }

    public static func evaluate(
        probes: Probes,
        applyHardeningIfEligible: Bool
    ) -> SovereignActivationResult {
        let env = probes.environment()
        let disabled = SovereignServingMode.isDisabledByOperator(in: env)
        let baseOutcome = probes.startupOutcome() ?? ProcessStartupHardening.Outcome(
            inherited: nil,
            remaining: nil,
            removalAccepted: false
        )
        let metal = probes.probeMetalDevice()
        let silicon = probes.detectSilicon()
        let sip = probes.sipEnabled()
        let secureBoot = probes.secureBootFull()
        let hardenedRuntime = probes.hardenedRuntimeEnabled()
        let verifier = probes.requestVerifier()
        let fileBackedMMapRequested = (env["DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "1"

        func buildPolicy(outcome: ProcessStartupHardening.Outcome) -> SovereignServingPolicy {
            SovereignServingPolicy(
                startupHardening: outcome,
                metalDevice: metal,
                siliconAssessment: silicon,
                tlsServerPinMode: .failClosed,
                requireCoordinatorSignature: verifier.requireSignature,
                pinnedSigningKeyCount: verifier.keys.count,
                jwsVerifiedBeforeECDH: verifier.requireSignature && !verifier.keys.isEmpty,
                ditGuardEnabled: silicon.featDITSupported,
                sealedCacheMetadataMode: .only,
                prefixCacheMode: .memoryOnly,
                idleKVEncryptionEnabled: true,
                gpuKVZeroOnRelease: true,
                weightLoadingMode: fileBackedMMapRequested ? .legacyFileBacked : .authenticatedAnonymousMemory,
                fileBackedMMapForbidden: !fileBackedMMapRequested,
                whisperLeakConfig: .sovereignDefault,
                suppressCleartextUsage: true,
                suppressLocalUsageHistory: true,
                sipEnabled: sip,
                secureBootFull: secureBoot,
                hardenedRuntimeEnabled: hardenedRuntime
            )
        }

        if disabled {
            let policy = buildPolicy(outcome: baseOutcome)
            let posture = SovereignPostureVector.from(
                policy: policy,
                weightsVerified: false,
                osBuild: probes.localOSBuild(),
                capturedAt: probes.now()
            )
            return SovereignActivationResult(
                active: false,
                tier: SovereignServingMode.standardTierName,
                disabledByOperator: true,
                policy: policy,
                violations: [],
                remediationLines: ["Sovereign tier disabled via \(SovereignServingMode.disableEnvironmentKey)=1 (dev escape hatch); serving standard tier."],
                postureVector: posture
            )
        }

        // Preflight checks everything except the sovereign-only hardening calls
        // (`PT_DENY_ATTACH`, `RLIMIT_CORE=0`, crash suppression) that are only
        // applied once preflight passes.
        let preflightHardening = ProcessStartupHardening.Outcome(
            inherited: baseOutcome.inherited,
            remaining: baseOutcome.remaining,
            removalAccepted: baseOutcome.removalAccepted,
            environmentScrubbed: baseOutcome.environmentScrubbed,
            scrubbedEnvironmentKeys: baseOutcome.scrubbedEnvironmentKeys,
            antiDebugEnabled: true,
            antiDebugErrno: 0,
            coreDumpsDisabled: true,
            crashSignalsSuppressed: true,
            altStackInstalled: true
        )
        let preflightPolicy = buildPolicy(outcome: preflightHardening)
        let preflightViolations = SovereignServingMode.evaluateViolations(preflightPolicy)

        guard preflightViolations.isEmpty else {
            let actualPolicy = buildPolicy(outcome: baseOutcome)
            let posture = SovereignPostureVector.from(
                policy: actualPolicy,
                weightsVerified: false,
                osBuild: probes.localOSBuild(),
                capturedAt: probes.now()
            )
            return SovereignActivationResult(
                active: false,
                tier: SovereignServingMode.standardTierName,
                disabledByOperator: false,
                policy: actualPolicy,
                violations: preflightViolations,
                remediationLines: SovereignRemediation.lines(for: preflightViolations),
                postureVector: posture
            )
        }

        if !applyHardeningIfEligible {
            let posture = SovereignPostureVector.from(
                policy: preflightPolicy,
                weightsVerified: true,
                osBuild: probes.localOSBuild(),
                capturedAt: probes.now()
            )
            return SovereignActivationResult(
                active: true,
                tier: SovereignServingMode.tierName,
                disabledByOperator: false,
                policy: preflightPolicy,
                violations: [],
                remediationLines: [],
                postureVector: posture
            )
        }

        // Preflight succeeded — arm sovereign-only process hardening now!
        let hardenedOutcome = probes.applySovereignHardening()
        let finalPolicy = buildPolicy(outcome: hardenedOutcome)
        let finalViolations = SovereignServingMode.evaluateViolations(finalPolicy)
        let active = finalViolations.isEmpty
        let posture = SovereignPostureVector.from(
            policy: finalPolicy,
            weightsVerified: active,
            osBuild: probes.localOSBuild(),
            capturedAt: probes.now()
        )
        return SovereignActivationResult(
            active: active,
            tier: active ? SovereignServingMode.tierName : SovereignServingMode.standardTierName,
            disabledByOperator: false,
            policy: finalPolicy,
            violations: finalViolations,
            remediationLines: SovereignRemediation.lines(for: finalViolations),
            postureVector: posture
        )
    }
}
