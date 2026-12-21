import Foundation

/// Reviewed measurements for one exact serving configuration. This is release
/// data, never a provider/operator assertion that can expand its own admission.
public struct ServingPerformanceProfile: Codable, Sendable, Equatable {
    public struct BatchPoint: Codable, Sendable, Equatable {
        public var width: Int
        public var decodeP10Tps: Double
        public var aggregateDecodeTps: Double
        public var prefillTps: Double
        public var firstContentP95Ms: Double

        enum CodingKeys: String, CodingKey {
            case width
            case decodeP10Tps = "decode_p10_tps"
            case aggregateDecodeTps = "aggregate_decode_tps"
            case prefillTps = "prefill_tps"
            case firstContentP95Ms = "first_content_p95_ms"
        }
    }

    public var id: String
    public var modelId: String
    public var artifactSha256: String
    public var providerVersion: String
    public var runtimeRevision: String
    public var kvBackend: String
    public var chipName: String
    public var gpuCores: UInt32
    public var memoryGb: UInt64
    public var contextTokensMax: Int
    public var maxConcurrency: Int
    public var wholeMacConcurrency: Int
    public var mixedPrefillTokenCap: Int?
    public var qualificationReportSha256: String
    public var batchCurve: [BatchPoint]
    public var mtp: ServingMTPConfiguration? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case modelId = "model_id"
        case artifactSha256 = "artifact_sha256"
        case providerVersion = "provider_version"
        case runtimeRevision = "runtime_revision"
        case kvBackend = "kv_backend"
        case chipName = "chip_name"
        case gpuCores = "gpu_cores"
        case memoryGb = "memory_gb"
        case contextTokensMax = "context_tokens_max"
        case maxConcurrency = "max_concurrency"
        case wholeMacConcurrency = "whole_mac_concurrency"
        case mixedPrefillTokenCap = "mixed_prefill_token_cap"
        case qualificationReportSha256 = "qualification_report_sha256"
        case batchCurve = "batch_curve"
        case mtp
    }

    /// Qualification cells remain in the content-addressed report, rather than
    /// growing each heartbeat or allocating a benchmark matrix at every load.
    var isValid: Bool {
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        func digest(_ value: String) -> Bool {
            value.count == 64 && value.unicodeScalars.allSatisfy(hex.contains)
        }
        guard !id.isEmpty, !modelId.isEmpty, digest(artifactSha256),
            digest(qualificationReportSha256), !providerVersion.isEmpty,
            runtimeRevision == ServingPerformanceProfiles.runtimeRevision,
            ["paged", "contiguous"].contains(kvBackend), !chipName.isEmpty,
            gpuCores > 0, memoryGb > 0, contextTokensMax > 0,
            (1...16).contains(maxConcurrency), (1...16).contains(wholeMacConcurrency),
            maxConcurrency <= wholeMacConcurrency,
            mixedPrefillTokenCap.map({ $0 >= 128 && $0 <= 512 }) ?? true,
            batchCurve.first?.width == 1,
            batchCurve.last?.width == maxConcurrency
        else { return false }
        guard mtp?.isValid ?? true else { return false }
        var previousWidth = 0
        var previousThroughput = 0.0
        for point in batchCurve {
            guard point.width > previousWidth, point.width <= maxConcurrency,
                point.decodeP10Tps.isFinite, point.decodeP10Tps >= 30,
                point.aggregateDecodeTps.isFinite, point.aggregateDecodeTps > 0,
                point.prefillTps.isFinite, point.prefillTps > 0, point.prefillTps <= 20_000,
                point.firstContentP95Ms.isFinite, point.firstContentP95Ms > 0,
                point.firstContentP95Ms <= max(3_000, 1.5 * batchCurve[0].firstContentP95Ms),
                previousWidth == 0 || point.aggregateDecodeTps >= previousThroughput * 1.1
            else { return false }
            previousWidth = point.width
            previousThroughput = point.aggregateDecodeTps
        }
        return true
    }
}

public enum ServingPerformanceProfiles {
    /// Changes whenever scheduler/backend semantics affecting qualification do.
    public static let runtimeRevision = "cbv2-first-content-v2"
    public static let legacyMaximumConcurrency = 8
    public static let maximumQualifiedConcurrency = 16
    public static let legacyWholeMacConcurrency = 24
    /// No M5 expansion is certified by the historical M4 B8 evidence. Add
    /// reviewed records alongside the coordinator mirror and measured report.
    static let reviewed: [ServingPerformanceProfile] = []

    /// Standalone loads have no coordinator attestation hash. Compute their
    /// artifact identity on demand when a reviewed model could qualify, even
    /// when reusable prefix caching is disabled. Scanning remains hash-free.
    static func requiresArtifactHash(
        modelID: String, profiles: [ServingPerformanceProfile] = reviewed
    ) -> Bool {
        profiles.contains { $0.isValid && $0.modelId == modelID }
    }

    static func resolve(
        modelID: String, artifactSHA256: String?, kvBackend: String,
        contextTokens: Int?, hardware: HardwareInfo?,
        environment: [String: String] = [:],
        mtp: ServingMTPConfiguration? = nil,
        providerVersion: String = ProviderCore.version,
        profiles: [ServingPerformanceProfile] = reviewed,
        modelType: String? = nil
    ) -> ServingPerformanceProfile? {
        guard runtimeOverridesAreAbsent(environment, modelType: modelType),
            let hash = artifactSHA256, let hardware, let contextTokens,
            contextTokens > 0
        else { return nil }
        return profiles.first { profile in
            profile.isValid && profile.modelId == modelID
                && profile.artifactSha256 == hash
                && profile.providerVersion == providerVersion
                && profile.kvBackend == kvBackend
                && profile.chipName == hardware.chipName
                && profile.gpuCores == hardware.gpuCores
                && profile.memoryGb == hardware.memoryGb
                && profile.mtp == mtp
                && contextTokens <= profile.contextTokensMax
        }
    }

    /// Carries explicit widths to final backend resolution. No expansion is
    /// admitted here: unknown profiles are clamped again after artifact/backend
    /// identity is available, before constructing the engine or advertising it.
    static func requestedConcurrency(_ configured: UInt64) -> Int {
        Int(min(max(1, configured), UInt64(maximumQualifiedConcurrency)))
    }

    /// Engine overrides change the measured runtime. MTP is matched separately
    /// against its exact verified assistant/configuration; arbitrary process
    /// tuning still cannot borrow a reviewed default curve. A reviewed native
    /// Qwen4 or Gemma 4 kernel, fusion, scheduling or default-off switch at its
    /// restoring value or default is not tuning (`Qwen4KillSwitches` /
    /// `Gemma4KillSwitches`); a switch that changes how many rows batch or
    /// speculate, an on value, or an unknown key still is. Release defaults
    /// injected by `SDKFeatureDefaults` are not operator overrides.
    static func runtimeOverridesAreAbsent(_ environment: [String: String], modelType: String? = nil) -> Bool {
        runtimeOverridesAreAbsent(environment, modelType: modelType, injected: SDKFeatureDefaults.injectedKeys)
    }

    /// The same gate with an explicit set of release-injected keys, so a
    /// read-only diagnostic can evaluate operator-set values without the
    /// calling process's applied defaults.
    static func runtimeOverridesAreAbsent(
        _ environment: [String: String], modelType: String? = nil, injected: Set<String>
    ) -> Bool {
        !environment.keys.contains { key in
            if SDKFeatureDefaults.isInjected(key, in: environment, injected: injected) {
                return false
            }
            if key == EngineV2Factory.qwen4A3BStripeKey {
                return EngineV2Factory.qwen4A3BStripeOverride(modelType: modelType, environment: environment) != nil
            }
            if let value = environment[key], Qwen4KillSwitches.keepsServingProfile(key: key, value: value) {
                return false
            }
            if let value = environment[key], Gemma4KillSwitches.keepsServingProfile(key: key, value: value) {
                return false
            }
            if key == "DARKBLOOM_CERTIFIED_TOKENS" {
                let raw = (environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                return ["0", "false", "off", "no"].contains(raw)
            }
            if key == EngineV2KVQuantizationPolicy.environmentKey {
                return (try? EngineV2KVQuantizationPolicy.parseSelection(environment[key] ?? "")) != .native
            }
            if key == EngineV2KVQuantizationPolicy.checkpointEnvironmentKey {
                return (try? EngineV2KVQuantizationPolicy.parseSelection(
                    environment[key] ?? "", purpose: .checkpoint)) == nil
            }
            return key == "MLXFAST_QWEN4_HC_PAIRS"
                || key.hasPrefix("DARKBLOOM_CBV2_") || key.hasPrefix("DARKBLOOM_QWEN4_")
                || key.hasPrefix("DARKBLOOM_GEMMA4_") || key.hasPrefix("DARKBLOOM_GEMMA_")
        }
    }

    static func validDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Posture for reviewed profiles and deadline profiles: Low Power Mode off
    /// and nominal thermal state. The bridge reads the posture through its
    /// `servingPosture` (by default `ProcessInfo`).
    static func postureAllowsExpansion(lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState) -> Bool {
        !lowPowerMode && thermalState == .nominal
    }

    /// Posture for the automatic width (no reviewed profile): Low Power Mode off
    /// and a thermal state of nominal or fair. A Mac Studio under sustained load
    /// sits at fair, where macOS takes only minor measures; serious and critical
    /// still return the bridge to the unqualified width. Reviewed profiles and
    /// deadline profiles keep `postureAllowsExpansion` (nominal).
    static func postureAllowsAutomaticWidth(
        lowPowerMode: Bool, thermalState: ProcessInfo.ThermalState
    ) -> Bool {
        guard !lowPowerMode else { return false }
        switch thermalState {
        case .nominal, .fair: return true
        case .serious, .critical: return false
        @unknown default: return false
        }
    }

    public static func concurrency(configured: UInt64, profile: ServingPerformanceProfile? = nil) -> Int {
        let ceiling = profile?.isValid == true ? profile!.maxConcurrency : legacyMaximumConcurrency
        return Int(min(max(1, configured), UInt64(ceiling)))
    }

    /// Automatic width without a reviewed profile. Models on the native `auto`
    /// paged allowlist start at the legacy ceiling on M5 Pro, Max and Ultra:
    /// production paged decode on those chips keeps adding aggregate
    /// throughput through B=8, whereas the default of 4 came from a contiguous
    /// M4 curve that flattened at B=4. The B=8 activation reserve already
    /// covers this width, Low Power Mode or a serious or critical thermal state
    /// returns the bridge to the configured width (`postureAllowsAutomaticWidth`;
    /// fair keeps it), and the coordinator's per-model quality cap still
    /// bounds admission. Models paged only by explicit selection or live
    /// packed quantization keep the configured width.
    static func automaticConcurrency(
        configured: Int, modelID: String?, backend: EngineV2KVBackendKind,
        chipIdentity: (family: ChipFamily, tier: ChipTier)?
    ) -> Int {
        guard backend == .paged,
            EngineV2KVBackendPolicy.preferredBackend(selection: .auto, modelID: modelID) == .paged,
            let chipIdentity, chipIdentity.family == .m5,
            [ChipTier.pro, .max, .ultra].contains(chipIdentity.tier)
        else { return configured }
        return max(configured, legacyMaximumConcurrency)
    }

    /// Configured defaults and exact operator overrides, shared by status and
    /// doctor. Loaded-slot telemetry owns the final runtime/architecture cap.
    public static func summary(backend: BackendSettings) -> String {
        let configured = backend.engineV2MaxConcurrent
        let prefix = !backend.engineV2MaxConcurrentIsExplicit
            ? "Automatic default; unknown profiles keep default \(BackendSettings.defaultEngineV2MaxConcurrent)"
                + " (\(legacyMaximumConcurrency) for automatically paged models on M5 Pro, Max and Ultra)" :
            "Default operator cap \(configured); unknown profiles keep cap \(concurrency(configured: configured))"
        let overrides = backend.engineV2MaxConcurrentByModel.sorted { $0.key < $1.key }.map { entry in
            let fallback = concurrency(configured: entry.value)
            let bound = UInt64(fallback) == entry.value ? "" : " (unknown profile: \(fallback))"
            return "\(entry.key)=\(entry.value)\(bound)"
        }
        let models = overrides.isEmpty ? "" : "; model overrides: " + overrides.joined(separator: ", ")
        return prefix + models + "; higher widths require an exact reviewed model/runtime/hardware profile"
    }
}
