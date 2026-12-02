import DarkbloomProcessHardening
import Foundation

/// Thread-safe per-connection negotiation state between a sovereign-hardened Mac
/// and the coordinator.
///
/// **Zero-regression rollout safety (R2-P0-1):**
/// Local host hardening (`MetalCaptureGuard`, M3+ floor, `PT_DENY_ATTACH`,
/// `RLIMIT_CORE=0`, `.ips` crash suppression, `PSTATE.DIT`, memory-only prefix
/// cache, local usage-history suppression, and synchronous TLS SPKI pinning)
/// auto-activates on compliant M3+ Macs with ZERO user setup.
///
/// Wire-protocol enforcement (requiring coordinator Ed25519 JWS signatures,
/// refusing outer cleartext `cache_scope`, and enabling multi-event Whisper
/// Leak coalescing + 25 ms SSE comment heartbeats) activates ONLY once the
/// connected coordinator acknowledges them via `register_ack` (`sovereign_accepted`,
/// `whisper_leak_v1`). Legacy coordinators interoperate with zero rejected
/// frames and standard single-event SSE chunks!
public final class SovereignSessionNegotiation: @unchecked Sendable {
    private let lock = NSLock()
    private var _sovereignWireAccepted = false
    private var _whisperLeakV1Accepted = false

    public init() {}

    /// True iff the current coordinator session acknowledged `sovereign_accepted == true`
    /// (enabling strict inbound JWS + `SealedCacheMetadata="only"` wire enforcement).
    public var sovereignWireAccepted: Bool {
        lock.withLock { _sovereignWireAccepted }
    }

    /// True iff the current coordinator session acknowledged `whisper_leak_v1`
    /// (enabling 25 ms multi-event SSE coalescing + 256 B comment padding + cover heartbeats).
    public var whisperLeakV1Accepted: Bool {
        lock.withLock { _whisperLeakV1Accepted }
    }

    /// Applies a coordinator `register_ack` (or `trust_status` feature flags)
    /// for the current connection.
    public func apply(sovereignAccepted: Bool, whisperLeakV1: Bool) {
        lock.withLock {
            _sovereignWireAccepted = sovereignAccepted
            _whisperLeakV1Accepted = sovereignAccepted && whisperLeakV1
        }
    }

    /// Resets negotiation state on disconnect/reconnect so a replacement
    /// connection never inherits a prior coordinator's negotiated capabilities.
    public func reset() {
        lock.withLock {
            _sovereignWireAccepted = false
            _whisperLeakV1Accepted = false
        }
    }
}

/// Outcome of evaluating (and optionally arming) ZTEP v0 Sovereign Serving Mode.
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
    public struct Probes: Sendable {
        public let environment: @Sendable () -> [String: String]
        public let startupOutcome: @Sendable () -> ProcessStartupHardening.Outcome?
        public let applySovereignHardening: @Sendable () -> ProcessStartupHardening.Outcome
        public let isDebuggerAttached: @Sendable () -> Bool
        public let probeMetalDevice: @Sendable () -> MetalCaptureGuard.VerifiedDevice?
        public let detectSilicon: @Sendable () -> SiliconGenerationAssessment
        public let coordinatorURL: @Sendable () -> String
        public let expectedCoordinatorHost: @Sendable () -> String
        public let sipEnabled: @Sendable () -> Bool
        public let secureBootPolicy: @Sendable () -> SecureBootPolicy
        public let hardenedRuntimeEnabled: @Sendable () -> Bool
        public let requestVerifier: @Sendable () -> CoordinatorRequestVerifier
        public let localOSBuild: @Sendable () -> String?
        public let now: @Sendable () -> Date

        public init(
            environment: @escaping @Sendable () -> [String: String],
            startupOutcome: @escaping @Sendable () -> ProcessStartupHardening.Outcome?,
            applySovereignHardening: @escaping @Sendable () -> ProcessStartupHardening.Outcome,
            isDebuggerAttached: @escaping @Sendable () -> Bool,
            probeMetalDevice: @escaping @Sendable () -> MetalCaptureGuard.VerifiedDevice?,
            detectSilicon: @escaping @Sendable () -> SiliconGenerationAssessment,
            coordinatorURL: @escaping @Sendable () -> String,
            expectedCoordinatorHost: @escaping @Sendable () -> String,
            sipEnabled: @escaping @Sendable () -> Bool,
            secureBootPolicy: @escaping @Sendable () -> SecureBootPolicy,
            hardenedRuntimeEnabled: @escaping @Sendable () -> Bool,
            requestVerifier: @escaping @Sendable () -> CoordinatorRequestVerifier,
            localOSBuild: @escaping @Sendable () -> String?,
            now: @escaping @Sendable () -> Date = Date.init
        ) {
            self.environment = environment
            self.startupOutcome = startupOutcome
            self.applySovereignHardening = applySovereignHardening
            self.isDebuggerAttached = isDebuggerAttached
            self.probeMetalDevice = probeMetalDevice
            self.detectSilicon = detectSilicon
            self.coordinatorURL = coordinatorURL
            self.expectedCoordinatorHost = expectedCoordinatorHost
            self.sipEnabled = sipEnabled
            self.secureBootPolicy = secureBootPolicy
            self.hardenedRuntimeEnabled = hardenedRuntimeEnabled
            self.requestVerifier = requestVerifier
            self.localOSBuild = localOSBuild
            self.now = now
        }

        public static func live(
            bootSecurity: BootSecuritySnapshot,
            coordinatorURL: String? = nil,
            buildEnvironment: BuildEnvironment = .current
        ) -> Probes {
            let expectedHost = CoordinatorServerPin.pin(for: buildEnvironment).host
            let targetURL = coordinatorURL ?? buildEnvironment.coordinatorWebSocketURL
            return Probes(
                environment: { ProcessInfo.processInfo.environment },
                startupOutcome: { ProcessStartupHardening.outcome },
                applySovereignHardening: { ProcessStartupHardening.applySovereign() },
                isDebuggerAttached: { ProcessNativeHardening.isDebuggerAttached() },
                probeMetalDevice: { try? MetalCaptureGuard.verifyNativeMetalDevice() },
                detectSilicon: { AppleSiliconFloorEvaluator.detectLive() },
                coordinatorURL: { targetURL },
                expectedCoordinatorHost: { expectedHost },
                sipEnabled: { bootSecurity.sipAtDefault },
                secureBootPolicy: { bootSecurity.secureBoot },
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

    /// Live activation called from `StartCommand+Modes` before model loading
    /// and `PanicHook.install()` (note: `StartupEnvironmentScrubber.scrubAllPOSIX()`
    /// already ran in `main.swift` `applyAtLaunch()` before `prepareServeRuntime`).
    public static func activateForServing(
        bootSecurity: BootSecuritySnapshot,
        coordinatorURL: String? = nil,
        buildEnvironment: BuildEnvironment = .current
    ) -> SovereignActivationResult {
        evaluate(
            probes: .live(
                bootSecurity: bootSecurity,
                coordinatorURL: coordinatorURL,
                buildEnvironment: buildEnvironment
            ),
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
        let debuggerAttached = probes.isDebuggerAttached()
        let metal = probes.probeMetalDevice()
        let silicon = probes.detectSilicon()
        let targetURLString = probes.coordinatorURL()
        let expectedHost = probes.expectedCoordinatorHost().lowercased()
        let actualHost = CoordinatorServerPin.normalizedHost(URL(string: targetURLString))
        let hostPinned = !expectedHost.isEmpty && actualHost == expectedHost
        let sip = probes.sipEnabled()
        let sbPolicy = probes.secureBootPolicy()
        let secureBootFull = (sbPolicy == .full)
        let secureBootUnknown = (sbPolicy == .unknown)
        let hardenedRuntime = probes.hardenedRuntimeEnabled()
        let verifier = probes.requestVerifier()
        let fileBackedMMapRequested = (env["DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"

        func buildPolicy(outcome: ProcessStartupHardening.Outcome) -> SovereignServingPolicy {
            SovereignServingPolicy(
                startupHardening: outcome,
                metalDevice: metal,
                siliconAssessment: silicon,
                coordinatorHostPinned: hostPinned,
                expectedCoordinatorHost: expectedHost,
                actualCoordinatorHost: actualHost,
                tlsServerPinMode: hostPinned ? .failClosed : .warnOnly,
                requireCoordinatorSignature: verifier.requireSignature,
                pinnedSigningKeyCount: verifier.keys.count,
                jwsVerifiedBeforeECDH: verifier.requireSignature && !verifier.keys.isEmpty,
                ditGuardEnabled: silicon.featDITSupported,
                sealedCacheMetadataMode: .only,
                // Genuinely enforced at runtime: ProviderLoop+ModelLoading disables
                // SSD prefix cache and ProviderLoop+InferenceHandler forces .memoryOnly.
                prefixCacheMode: .memoryOnly,
                // Honestly false until wired into live MLX/MemoryOnlyCheckpointTier paths:
                idleKVEncryptedActive: false,
                gpuKVZeroOnReleaseActive: false,
                // Honestly false at startup before any model is locally verified
                // against a pinned registry manifest (coordinator attests published
                // weight_hash values today; MLX C++ loads safetensors internally):
                weightManifestVerified: false,
                nonMMapWeightVaultActive: false,
                pleSSDMMapOffloadDisabled: !fileBackedMMapRequested,
                whisperLeakConfig: .sovereignDefault,
                // Honestly false until coordinator settles exclusively from encrypted_usage:
                cleartextUsageSuppressedActive: false,
                // Genuinely enforced at runtime in ProviderLoop+UsageHistory:
                suppressLocalUsageHistory: true,
                sipEnabled: sip,
                secureBootFull: secureBootFull,
                secureBootUnknown: secureBootUnknown,
                hardenedRuntimeEnabled: hardenedRuntime,
                debuggerAttached: debuggerAttached
            )
        }

        if disabled {
            let policy = buildPolicy(outcome: baseOutcome)
            let posture = SovereignPostureVector.from(
                policy: policy,
                sovereignWireNegotiated: false,
                whisperLeakNegotiatedActive: false,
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
                sovereignWireNegotiated: false,
                whisperLeakNegotiatedActive: false,
                osBuild: probes.localOSBuild(),
                capturedAt: probes.now()
            )
            return SovereignActivationResult(
                active: false,
                tier: SovereignServingMode.standardTierName,
                disabledByOperator: false,
                policy: actualPolicy,
                violations: preflightViolations,
                remediationLines: SovereignRemediation.lines(
                    for: preflightViolations,
                    expectedCoordinatorHost: expectedHost,
                    actualCoordinatorHost: actualHost
                ),
                postureVector: posture
            )
        }

        if !applyHardeningIfEligible {
            let posture = SovereignPostureVector.from(
                policy: preflightPolicy,
                sovereignWireNegotiated: false,
                whisperLeakNegotiatedActive: false,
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

        // Preflight succeeded (including `!debuggerAttached`) — arm sovereign
        // process hardening now without killing an attached lldb session.
        let hardenedOutcome = probes.applySovereignHardening()
        let finalPolicy = buildPolicy(outcome: hardenedOutcome)
        let finalViolations = SovereignServingMode.evaluateViolations(finalPolicy)
        let active = finalViolations.isEmpty
        let posture = SovereignPostureVector.from(
            policy: finalPolicy,
            sovereignWireNegotiated: false,
            whisperLeakNegotiatedActive: false,
            osBuild: probes.localOSBuild(),
            capturedAt: probes.now()
        )
        return SovereignActivationResult(
            active: active,
            tier: active ? SovereignServingMode.tierName : SovereignServingMode.standardTierName,
            disabledByOperator: false,
            policy: finalPolicy,
            violations: finalViolations,
            remediationLines: SovereignRemediation.lines(
                for: finalViolations,
                expectedCoordinatorHost: expectedHost,
                actualCoordinatorHost: actualHost
            ),
            postureVector: posture
        )
    }
}
