/// Provider configuration management.
///
/// Configuration is stored in TOML format at `~/.config/darkbloom/provider.toml`
/// (or an explicit `--config` path). The config includes:
///   - Provider identity (name, memory reserve)
///   - Backend settings (port, model, concurrency, idle timeout, MTP)
///   - Coordinator connection settings (URL, heartbeat interval)
///   - Scheduling windows
///   - Config-backed Gemma optimization controls
///
/// A default config is generated based on detected hardware when the provider
/// is first initialized. CLI flags can override config values at runtime.

import Foundation
import TOMLKit

// MARK: - Config structs

public struct ProviderSettings: Sendable, Equatable, Codable {
    public var name: String
    public var memoryReserveGB: UInt64
    public var autoUpdate: Bool
    /// When true (default), the watchdog relaunches the provider ~5 min after a
    /// crash. `false` opts out while keeping the provider installed.
    public var autoRestart: Bool
    /// Maximum random delay (seconds) inserted between staging a verified
    /// background auto-update bundle and beginning the drain+restart. Staggers
    /// fleet restarts after a release so every provider is not cold at once (the
    /// first_chunk_timeout storm at rollover). The delay sits strictly AFTER the
    /// download/verify security checks and the provider keeps serving while it
    /// waits. 0 disables jitter. Manual (`darkbloom update`) and startup updates
    /// are never jittered. Set `update_jitter_seconds` under `[provider]`.
    public var updateJitterSeconds: UInt64
    /// Opt-in provider-side pressure/drain signalling and predictive shedding
    /// (`pressure_signals`, beta id `pressure-signals`). Default false: with
    /// the switch off no pressure fields, capability bytes, event heartbeats
    /// or shedding run and the parent wire/admission path is byte-identical.
    public var pressureSignals: Bool
    /// OOM detection/containment (`oom_containment`, beta id
    /// `oom-containment`, environment override
    /// `DARKBLOOM_PROVIDER_OOM_CONTAINMENT`). Default true: setting
    /// `oom_containment = false` or `DARKBLOOM_PROVIDER_OOM_CONTAINMENT=0`
    /// restores the parent memory-protection path unchanged.
    public var oomContainment: Bool

    public init(
        name: String,
        memoryReserveGB: UInt64 = 4,
        autoUpdate: Bool = true,
        autoRestart: Bool = true,
        updateJitterSeconds: UInt64 = 300,
        pressureSignals: Bool = false,
        oomContainment: Bool = true
    ) {
        self.name = name
        self.memoryReserveGB = memoryReserveGB
        self.autoUpdate = autoUpdate
        self.autoRestart = autoRestart
        self.updateJitterSeconds = updateJitterSeconds
        self.pressureSignals = pressureSignals
        self.oomContainment = oomContainment
    }

    enum CodingKeys: String, CodingKey {
        case name
        case memoryReserveGB = "memory_reserve_gb"
        case autoUpdate = "auto_update"
        case autoRestart = "auto_restart"
        case updateJitterSeconds = "update_jitter_seconds"
        case pressureSignals = "pressure_signals"
        case oomContainment = "oom_containment"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? BuildEnvironment.current.cliName
        self.memoryReserveGB = try container.decodeIfPresent(UInt64.self, forKey: .memoryReserveGB) ?? 4
        self.autoUpdate = try container.decodeIfPresent(Bool.self, forKey: .autoUpdate) ?? true
        self.autoRestart = try container.decodeIfPresent(Bool.self, forKey: .autoRestart) ?? true
        self.updateJitterSeconds = try container.decodeIfPresent(UInt64.self, forKey: .updateJitterSeconds) ?? 300
        self.pressureSignals = try container.decodeIfPresent(Bool.self, forKey: .pressureSignals) ?? false
        self.oomContainment = try container.decodeIfPresent(Bool.self, forKey: .oomContainment) ?? true
    }
}
/// Operator policy for multi-token prediction.
///
/// `auto` enables embedded Qwen-family and native MiMo heads, plus the separately published
/// assistants for exact `gemma-4-26b-qat-4bit`, Bonsai 9B and Muse Glimmer 30B targets. Other Gemma artifacts
/// and Qwen checkpoints without an embedded declaration require explicit `on`, and so does
/// Nemotron Lightning's embedded head: it speculates for one request only and charges head
/// state per context token, so its plain decode serves more requests per Mac, faster.
/// Model IDs are exact catalog identities; model types retain the funnel's
/// case/whitespace normalization.
///
/// The declaration alone never activates anything: full artifact inspection
/// and the process-wide kill switch remain enforced by the generic funnel
/// or strict native MiMo loader. Metadata intent alone never proves activation.
public enum MTPMode: String, Sendable, Equatable, Codable {
    case auto
    case on
    case off

    /// `model_type` values whose embedded heads self-activate under `auto`.
    /// The generic funnel and native MiMo loader remain the authorities on
    /// genuine artifact eligibility. This set only selects automatic intent;
    /// it cannot create an assistant or bypass native head/owner validation.
    static let automaticEmbeddedModelTypes: Set<String> = [
        "qwen3_5", "qwen3_5_moe", "qwen4_exp", "qwen4_exp_text", "qwen4_moe", "qwen4_moe_text", "mimo_v2",
        // Inkling 2 Mini's DSpark drafter beside its checkpoint (`mtp.safetensors`).
        "inkling2_loop",
    ]

    /// Measured Apple Silicon chip families where default automatic MTP (DFlash)
    /// for Muse Glimmer 30B has real-weights greedy parity + peak-RAM
    /// verification. Unmeasured or unknown families default MTP OFF under `.auto`
    /// (explicit `mtp_mode = "on"` still allows opting in).
    public static let museGlimmerAutomaticMTPChipFamilies: Set<ChipFamily> = [.m4, .m5]

    private static let detectedChipFamily: ChipFamily? = (try? HardwareDetector.detect())?.chipFamily

    public static func isMuseGlimmerAutomaticMTPAllowed(chipFamily: ChipFamily?) -> Bool {
        guard let chipFamily else { return false }
        return museGlimmerAutomaticMTPChipFamilies.contains(chipFamily)
    }

    static func isAutomaticExternalTarget(
        modelType: String?,
        modelID: String?,
        chipFamily: ChipFamily? = detectedChipFamily
    ) -> Bool {
        (modelID == "gemma-4-26b-qat-4bit"
            && SpecDecArtifactFunnel.isGemma4Target(modelType: modelType))
            || Bonsai9BModelPolicy.matches(modelId: modelID, modelType: modelType)
            || (MuseGlimmerModelPolicy.matches(modelId: modelID, modelType: modelType)
                && Self.isMuseGlimmerAutomaticMTPAllowed(chipFamily: chipFamily))
    }

    /// GLM serves only through its embedded-MTP native owner, and its managed
    /// loader validates the trained head, so automatic intent needs no config
    /// declaration probe. `off` and the process kill switch still disable it.
    private static func isAutomaticGLM5NextTarget(modelType: String?) -> Bool {
        modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "glm5_next"
    }

    func enablesMTP(
        forModelType modelType: String?,
        embeddedArtifactDeclared: Bool,
        modelID: String? = nil,
        chipFamily: ChipFamily? = detectedChipFamily
    ) -> Bool {
        switch self {
        case .on:
            return true
        case .off:
            return false
        case .auto:
            if Self.isAutomaticExternalTarget(
                modelType: modelType, modelID: modelID, chipFamily: chipFamily
            ) || Self.isAutomaticGLM5NextTarget(modelType: modelType) {
                return true
            }
            guard embeddedArtifactDeclared,
                let raw = modelType?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased(), !raw.isEmpty
            else { return false }
            return Self.automaticEmbeddedModelTypes.contains(raw)
        }
    }

    /// Startup warms metadata only for eligible external assistants. Embedded
    /// Qwen, Nemotron and native MiMo heads resolve from their checkpoint and need no catalog request.
    func requiresCatalogPrewarm(
        forModelType modelType: String?,
        modelID: String,
        chipFamily: ChipFamily? = detectedChipFamily
    ) -> Bool {
        switch self {
        case .off:
            return false
        case .auto:
            return Self.isAutomaticExternalTarget(
                modelType: modelType, modelID: modelID, chipFamily: chipFamily)
        case .on:
            return Self.isAutomaticExternalTarget(
                modelType: modelType, modelID: modelID, chipFamily: chipFamily)
                || MuseGlimmerModelPolicy.matches(modelId: modelID, modelType: modelType)
                || SpecDecArtifactFunnel.isGemma4Target(modelType: modelType)
                || SpecDecArtifactFunnel.isInlineTarget(modelType: modelType)
        }
    }
}


public struct BackendSettings: Sendable, Equatable, Codable {
    public var port: UInt16
    public var model: String?
    /// Explicitly selected HuggingFace hub directory; unset preserves the legacy home cache.
    public var modelCacheDirectory: String?
    /// Which models to advertise to the network. If empty, all downloaded models
    /// are advertised. If set, only these models are offered.
    public var enabledModels: [String]
    /// Minutes of inactivity before the backend is shut down to free GPU memory.
    /// 0 = never shut down. Default: 60 (1 hour).
    public var idleTimeoutMins: UInt64
    /// Maximum number of models to keep resident at once. This bounds
    /// coordinator-driven preloads so advertised model count cannot become a
    /// memory-unbounded slot cap.
    public var maxModelSlots: UInt64
    /// Explicit network residency control; advertising all cached models is not consent.
    public var modelAutopilot: ModelAutopilotSettings
    /// Downloads Autopilot may make on the operator's behalf
    /// (`[backend.autopilot_downloads]`). nil (table absent) means the
    /// defaults: on, no caps, the built-in reserve; optional so a written
    /// default never shadows a later built-in change.
    /// Provider configuration, not consent: changing it never bumps the
    /// Autopilot revision.
    public var autopilotDownloads: AutopilotDownloadSettings?
    /// Box-wide concurrent-request cap per v2 engine slot
    /// (`engine_v2_max_concurrent` under `[backend]`). Default
    /// ``defaultEngineV2MaxConcurrent`` — 4, the knee of the measured
    /// contiguous batch curve: aggregate throughput is flat from B=4 to B=8
    /// and collapses below it (B=3 is -7.5%, B=2 is -41%), while per-request
    /// decode is aggregate/B (`docs/reports/2026-07-25-paged-gate-results.md`).
    ///
    /// Missing configuration selects the exact reviewed model/runtime/hardware
    /// profile when one exists; unknown profiles retain default 4 and ceiling 8,
    /// except that models on the native `auto` paged allowlist start at 8 on
    /// M5 Pro, Max and Ultra (`ServingPerformanceProfiles.automaticConcurrency`).
    /// Explicit values remain upper bounds. Widths up to 16 require a reviewed
    /// profile after backend resolution, physical fit and shared-Mac admission.
    /// Heartbeats report the final effective cap, never the requested ceiling.
    public var engineV2MaxConcurrent: UInt64 {
        didSet { engineV2MaxConcurrentIsExplicit = true }
    }
    public private(set) var engineV2MaxConcurrentIsExplicit: Bool
    /// Optional per-model override map
    /// (`engine_v2_max_concurrent_by_model` under `[backend]`, TOML table
    /// of model id → cap). The same qualification bounds apply. Missing ids use
    /// `engineV2MaxConcurrent`.
    public var engineV2MaxConcurrentByModel: [String: UInt64]
    /// CBv2 KV-backend selection (`engine_v2_kv_backend` under
    /// `[backend]`): quantized "auto" requires paged; native "auto" follows
    /// `EngineV2KVBackendPolicy.preferredBackend`. "paged" and "contiguous"
    /// are explicit selections. `DARKBLOOM_CBV2_PAGED_KV` is a
    /// negative-polarity kill switch and cannot turn paged on.
    /// Native automatic paged failures may fall back, but a box that cannot
    /// construct an explicitly requested paged backend REFUSES the load
    /// (`EngineV2ProductionError.pagedUnavailable` ⇒ 503, the coordinator
    /// reroutes) rather than degrading, because refusal is reserved for a
    /// selection someone asked for by name.
    /// VLM slots are NOT forced to contiguous by the veto in
    /// `EngineV2KVBackendPolicy.applySlotVetoes` (`guard isVLM,
    /// !pagedHonorsSpanMasks`): it fires only when the paged cache does
    /// not affirm span masks, and
    /// `PagedLayerCache.honorsSpanMaskContextsByConstruction` — what
    /// `EngineV2SlotFactory` passes — is `true`, so the veto is inert and
    /// an explicit "paged" VLM slot gets paged like any other.
    /// The fleet kill switch `DARKBLOOM_CBV2_PAGED_KV=0` forces contiguous;
    /// live quantization then refuses until native precision is selected.
    /// Eligible complete checkpoints keep their independent storage codec
    /// when live execution resolves to contiguous.
    /// See `EngineV2KVBackendPolicy`.
    public var engineV2KVBackend: String
    /// Optional per-model override map (`engine_v2_kv_backend_by_model`
    /// under `[backend]`, TOML table of model id → "auto" | "paged" |
    /// "contiguous"). Missing ids use `engineV2KVBackend`.
    public var engineV2KVBackendByModel: [String: String]
    /// Live attention precision; native is the default. MiMo stays native.
    /// Explicit contiguous storage requires native precision.
    public var engineV2KVQuantization: String
    public var engineV2KVQuantizationByModel: [String: String]
    /// Requested precision for eligible complete checkpoints; balanced K4/V4
    /// is the default, independent of live attention. MiMo stays native.
    public var engineV2KVCheckpointQuantization: String
    public var engineV2KVCheckpointQuantizationByModel: [String: String]
    /// Startup model preload (default true) for coordinator and standalone
    /// serving. An explicit `preload_models` list takes precedence; otherwise
    /// previously loaded models go first, then the selected models. The
    /// coordinator path preloads before registration, bounded by the timeout
    /// below. The standalone path preloads before its HTTP listener starts.
    /// `startup_preload = false` disables the startup load in either mode.
    public var startupPreload: Bool
    /// Models to preload at startup, in this order. Empty (default) uses the
    /// selected serving set, prioritizing previously loaded models on the
    /// coordinator path. Ids outside the selected set are skipped with a
    /// warning. Set `preload_models = ["..."]` under `[backend]`.
    public var preloadModels: [String]
    /// Upper bound (seconds) the provider defers coordinator registration while
    /// the startup preload runs. If the preload finishes sooner, it registers
    /// warm immediately; on timeout it registers anyway (availability beats
    /// perfection — a lone provider for a model must still serve it cold) and
    /// the remaining loads finish in the background. Default 120s covers a
    /// ~26 GB weight load + engine warmup with margin.
    public var startupPreloadTimeoutSecs: UInt64
    /// Coordinator-connected startup only: after each preload, run a 1-token
    /// greedy decode through the model's EngineV2 bridge so
    /// Metal JIT, compiled buckets, and the chat-template render are warm
    /// before the first routed request. Default true. Failure is fail-open
    /// (WARN telemetry, model stays advertised) unless
    /// `startup_selftest_fail_closed = true`. Standalone `--local` preloads
    /// weights and the engine but does not run a synthetic decode; its first
    /// request may still pay Metal JIT or compiled-bucket warmup.
    public var startupSelftest: Bool
    /// Coordinator-connected startup only: when true, a model whose startup
    /// self-test decode fails is unloaded and
    /// dropped from the advertised set for this run (fail-closed). Default
    /// false: availability beats perfection — a self-test failure may be
    /// transient and the model can still serve via the lazy-load path.
    public var startupSelftestFailClosed: Bool
    /// MTP (multi-token prediction / speculative decoding) policy
    /// (`mtp_mode` under `[backend]`, default `"auto"` — beta id `mtp`).
    /// Automatic mode activates Qwen3.5-family checkpoints (`qwen3_5`,
    /// `qwen3_5_moe`) that declare an embedded head (`mtplx_mtp`), and the
    /// catalog-declared assistants for exact `gemma-4-26b-qat-4bit` and Bonsai 9B identities.
    /// Native `mimo_v2` also requests its inspected embedded heads automatically.
    /// The retired boolean `mtp` key is ignored (and warned about, see
    /// ``retiredKeysPresent``); only `mtp_mode` is read or written.
    ///
    /// Artifact resolution/load remains fail-open to target-only decode, and
    /// `DARKBLOOM_CBV2_MTP=0` remains the final process-wide kill switch.
    public var mtpMode: MTPMode
    /// Explicit provider-side atomic first-token deadline policy. Nil means the
    /// key was absent, so runtime resolution inherits the legacy environment
    /// control and otherwise securely enforces. Optional encoding preserves
    /// that source distinction instead of materializing an explicit default.
    public var prefillDeadlineMode: PrefillDeadlineMode?
    /// Optional local drafter directory override (`mtp_drafter_path` under
    /// `[backend]`) — the canary path: `config.json` + `*.safetensors`, no R2
    /// involved. Takes precedence over the `spec_dec` download when set. nil
    /// (default) = resolve via the catalog's `spec_dec` pointer.
    public var mtpDrafterPath: String?
    /// MTP draft acceptance rule for sampled requests (`mtp_acceptance`
    /// under `[backend]`): `"exact"` or `"typical"`. nil (default, key
    /// absent) means "not set" and resolves to the built-in rule (typical,
    /// except exact for the Bonsai 9B candidate, Qwen3.5-9B, Gemma QAT and
    /// Qwen 3.8 27B).
    /// Optional on purpose: `TOMLEncoder` writes every non-optional key, and
    /// a written default would shadow every lower-precedence source for the
    /// life of the file. `typical` keeps a draft when the target's filtered
    /// probability for it clears an entropy-scaled floor; sampled output is
    /// then not distribution-exact. Greedy requests never change. See
    /// `MTPAcceptancePolicy`.
    public var mtpAcceptance: String?
    /// Optional per-model override map (`mtp_acceptance_by_model` under
    /// `[backend]`, TOML table of model id → "exact" | "typical"). Missing
    /// ids use `mtpAcceptance`.
    public var mtpAcceptanceByModel: [String: String]
    /// Optional per-model n-gram table residency (`qwen4_ngram_residency_by_model`
    /// under `[backend]`, TOML table of qualified native Qwen4 model id →
    /// `"memory"` | `"ssd"`). Missing ids keep their build's default
    /// (`Qwen4NgramResidency`); `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` wins.
    /// Encoded only when non-empty.
    public var qwen4NgramResidencyByModel: [String: String]
    /// `regrow_idle_unload` under `[backend]`: whether a regrow whose DURABLE
    /// budget can't keep every survivor's floor may unload an IDLE survivor
    /// (least recently used first). Default false: the regrow keeps every
    /// model and splits the budget as the re-slice does. Encoded only when set.
    public var regrowIdleUnload: Bool
    /// RETIRED `[backend]` keys found in the decoded provider.toml
    /// (`engine_v2`, `continuous_batching`, `adaptive_prefill`,
    /// `legacy_compiled_decode`, `kv_quant`, `mtp`). The keys parse cleanly — an
    /// old config must never brick a provider — but their values are
    /// IGNORED; startup emits one WARN per entry so operators notice the
    /// knob no longer exists. Not encoded back out.
    public internal(set) var retiredKeysPresent: [String] = []

    /// The box-wide concurrency cap, and the single source for BOTH the
    /// memberwise default and the ``init(from:)`` fallback.
    ///
    /// They are one constant because they drifted apart exactly once and it
    /// was expensive: the memberwise default moved 4 -> 8 while the decode
    /// fallback stayed at 4, so every provider that loaded a `provider.toml`
    /// — which is every provider in the fleet — silently kept B=4 while
    /// the release believed it had moved to 8.
    ///
    /// Moving this constant reaches FRESH INSTALLS ONLY: `TOMLEncoder` emits
    /// every non-optional key, so existing configs carry a literal that does
    /// not track the binary. Moving the fleet needs a config migration.
    public static let defaultEngineV2MaxConcurrent: UInt64 = 4

    public init(
        port: UInt16 = 8100,
        model: String? = nil,
        modelCacheDirectory: String? = nil,
        enabledModels: [String] = [],
        idleTimeoutMins: UInt64 = 60,
        maxModelSlots: UInt64 = 3,
        engineV2MaxConcurrent: UInt64? = nil,
        engineV2MaxConcurrentByModel: [String: UInt64] = [:],
        engineV2KVBackend: String = "auto",
        engineV2KVBackendByModel: [String: String] = [:],
        engineV2KVQuantization: String = "native",
        engineV2KVQuantizationByModel: [String: String] = [:],
        engineV2KVCheckpointQuantization: String = "balanced",
        engineV2KVCheckpointQuantizationByModel: [String: String] = [:],
        startupPreload: Bool = true,
        preloadModels: [String] = [],
        startupPreloadTimeoutSecs: UInt64 = 120,
        startupSelftest: Bool = true,
        startupSelftestFailClosed: Bool = false,
        mtpMode: MTPMode = .auto,
        prefillDeadlineMode: PrefillDeadlineMode? = nil,
        mtpDrafterPath: String? = nil,
        mtpAcceptance: String? = nil,
        mtpAcceptanceByModel: [String: String] = [:],
        qwen4NgramResidencyByModel: [String: String] = [:],
        modelAutopilot: ModelAutopilotSettings = .init(),
        autopilotDownloads: AutopilotDownloadSettings? = nil,
        regrowIdleUnload: Bool = false
    ) {
        self.port = port
        self.model = model
        self.modelCacheDirectory = modelCacheDirectory
        self.enabledModels = enabledModels
        self.idleTimeoutMins = idleTimeoutMins
        self.maxModelSlots = maxModelSlots
        self.engineV2MaxConcurrent = engineV2MaxConcurrent ?? Self.defaultEngineV2MaxConcurrent
        self.engineV2MaxConcurrentIsExplicit = engineV2MaxConcurrent != nil
        self.engineV2MaxConcurrentByModel = engineV2MaxConcurrentByModel
        self.engineV2KVBackend = engineV2KVBackend
        self.engineV2KVBackendByModel = engineV2KVBackendByModel
        self.engineV2KVQuantization = engineV2KVQuantization
        self.engineV2KVQuantizationByModel = engineV2KVQuantizationByModel
        self.engineV2KVCheckpointQuantization = engineV2KVCheckpointQuantization
        self.engineV2KVCheckpointQuantizationByModel = engineV2KVCheckpointQuantizationByModel
        self.startupPreload = startupPreload
        self.preloadModels = preloadModels
        self.startupPreloadTimeoutSecs = startupPreloadTimeoutSecs
        self.startupSelftest = startupSelftest
        self.startupSelftestFailClosed = startupSelftestFailClosed
        self.mtpMode = mtpMode
        self.prefillDeadlineMode = prefillDeadlineMode
        self.mtpDrafterPath = mtpDrafterPath
        self.mtpAcceptance = mtpAcceptance
        self.mtpAcceptanceByModel = mtpAcceptanceByModel
        self.qwen4NgramResidencyByModel = qwen4NgramResidencyByModel
        self.modelAutopilot = modelAutopilot
        self.autopilotDownloads = autopilotDownloads
        self.regrowIdleUnload = regrowIdleUnload
    }

    enum CodingKeys: String, CodingKey {
        case port
        case model
        case modelCacheDirectory = "model_cache_directory"
        case enabledModels = "enabled_models"
        case idleTimeoutMins = "idle_timeout_mins"
        case maxModelSlots = "max_model_slots"
        case modelAutopilot = "model_autopilot"
        case autopilotDownloads = "autopilot_downloads"
        case engineV2MaxConcurrent = "engine_v2_max_concurrent"
        case engineV2MaxConcurrentByModel = "engine_v2_max_concurrent_by_model"
        case engineV2KVBackend = "engine_v2_kv_backend"
        case engineV2KVBackendByModel = "engine_v2_kv_backend_by_model"
        case engineV2KVQuantization = "engine_v2_kv_quantization"
        case engineV2KVQuantizationByModel = "engine_v2_kv_quantization_by_model"
        case engineV2KVCheckpointQuantization = "engine_v2_kv_checkpoint_quantization"
        case engineV2KVCheckpointQuantizationByModel = "engine_v2_kv_checkpoint_quantization_by_model"
        case startupPreload = "startup_preload"
        case preloadModels = "preload_models"
        case startupPreloadTimeoutSecs = "startup_preload_timeout_secs"
        case startupSelftest = "startup_selftest"
        case startupSelftestFailClosed = "startup_selftest_fail_closed"
        case mtpMode = "mtp_mode"
        case prefillDeadlineMode = "prefill_deadline_mode"
        case mtpDrafterPath = "mtp_drafter_path"
        case mtpAcceptance = "mtp_acceptance"
        case mtpAcceptanceByModel = "mtp_acceptance_by_model"
        case qwen4NgramResidencyByModel = "qwen4_ngram_residency_by_model"
        case regrowIdleUnload = "regrow_idle_unload"
    }

    /// RETIRED `[backend]` keys: parsed for presence only, values ignored.
    /// See `retiredKeysPresent`. v0.7.5 (one engine) retired the four
    /// selection knobs; v0.8.0 retired `kv_quant` along with the KV
    /// quantization feature itself; v0.9.10 retired the pre-tri-state boolean
    /// `mtp` (superseded by `mtp_mode`, which v0.8.14+ already wrote).
    private enum RetiredCodingKeys: String, CodingKey, CaseIterable {
        case continuousBatching = "continuous_batching"
        case adaptivePrefill = "adaptive_prefill"
        case engineV2 = "engine_v2"
        case legacyCompiledDecode = "legacy_compiled_decode"
        case kvQuant = "kv_quant"
        case mtp
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 8100
        self.model = try container.decodeIfPresent(String.self, forKey: .model)
        self.modelCacheDirectory = try container.decodeIfPresent(String.self, forKey: .modelCacheDirectory)
        self.enabledModels = try container.decodeIfPresent([String].self, forKey: .enabledModels) ?? []
        self.idleTimeoutMins = try container.decodeIfPresent(UInt64.self, forKey: .idleTimeoutMins) ?? 60
        self.maxModelSlots = try container.decodeIfPresent(UInt64.self, forKey: .maxModelSlots) ?? 3
        self.modelAutopilot = try container.decodeIfPresent(ModelAutopilotSettings.self, forKey: .modelAutopilot) ?? .init()
        self.autopilotDownloads = try container.decodeIfPresent(AutopilotDownloadSettings.self, forKey: .autopilotDownloads)
        self.engineV2MaxConcurrentIsExplicit = container.contains(.engineV2MaxConcurrent)
        self.engineV2MaxConcurrent =
            try container.decodeIfPresent(UInt64.self, forKey: .engineV2MaxConcurrent)
            ?? Self.defaultEngineV2MaxConcurrent
        self.engineV2MaxConcurrentByModel =
            try container.decodeIfPresent(
                [String: UInt64].self, forKey: .engineV2MaxConcurrentByModel) ?? [:]
        self.engineV2KVBackend =
            try container.decodeIfPresent(String.self, forKey: .engineV2KVBackend) ?? "auto"
        self.engineV2KVBackendByModel =
            try container.decodeIfPresent(
                [String: String].self, forKey: .engineV2KVBackendByModel) ?? [:]
        self.engineV2KVQuantization =
            try container.decodeIfPresent(String.self, forKey: .engineV2KVQuantization) ?? "native"
        self.engineV2KVQuantizationByModel =
            try container.decodeIfPresent([String: String].self, forKey: .engineV2KVQuantizationByModel) ?? [:]
        self.engineV2KVCheckpointQuantization =
            try container.decodeIfPresent(String.self, forKey: .engineV2KVCheckpointQuantization) ?? "balanced"
        self.engineV2KVCheckpointQuantizationByModel =
            try container.decodeIfPresent([String: String].self, forKey: .engineV2KVCheckpointQuantizationByModel) ?? [:]
        self.startupPreload = try container.decodeIfPresent(Bool.self, forKey: .startupPreload) ?? true
        self.preloadModels = try container.decodeIfPresent([String].self, forKey: .preloadModels) ?? []
        self.startupPreloadTimeoutSecs =
            try container.decodeIfPresent(UInt64.self, forKey: .startupPreloadTimeoutSecs) ?? 120
        self.startupSelftest = try container.decodeIfPresent(Bool.self, forKey: .startupSelftest) ?? true
        self.startupSelftestFailClosed =
            try container.decodeIfPresent(Bool.self, forKey: .startupSelftestFailClosed) ?? false
        self.mtpMode = try container.decodeIfPresent(MTPMode.self, forKey: .mtpMode) ?? .auto
        self.prefillDeadlineMode =
            try container.decodeIfPresent(
                PrefillDeadlineMode.self,
                forKey: .prefillDeadlineMode)
        self.mtpDrafterPath = try container.decodeIfPresent(String.self, forKey: .mtpDrafterPath)
        self.mtpAcceptance = try container.decodeIfPresent(String.self, forKey: .mtpAcceptance)
        self.mtpAcceptanceByModel =
            try container.decodeIfPresent(
                [String: String].self, forKey: .mtpAcceptanceByModel) ?? [:]
        self.qwen4NgramResidencyByModel =
            try container.decodeIfPresent(
                [String: String].self, forKey: .qwen4NgramResidencyByModel) ?? [:]
        self.regrowIdleUnload = try container.decodeIfPresent(Bool.self, forKey: .regrowIdleUnload) ?? false
        // Retired keys: presence-only scan so startup can WARN (values are
        // ignored; an old provider.toml must keep loading cleanly).
        let retired = try decoder.container(keyedBy: RetiredCodingKeys.self)
        self.retiredKeysPresent = RetiredCodingKeys.allCases
            .filter { retired.contains($0) }
            .map(\.rawValue)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(port, forKey: .port)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(modelCacheDirectory, forKey: .modelCacheDirectory)
        try container.encode(enabledModels, forKey: .enabledModels)
        try container.encode(idleTimeoutMins, forKey: .idleTimeoutMins)
        try container.encode(maxModelSlots, forKey: .maxModelSlots)
        try container.encode(modelAutopilot, forKey: .modelAutopilot)
        try container.encodeIfPresent(autopilotDownloads, forKey: .autopilotDownloads)
        if engineV2MaxConcurrentIsExplicit {
            try container.encode(engineV2MaxConcurrent, forKey: .engineV2MaxConcurrent)
        }
        try container.encode(engineV2MaxConcurrentByModel, forKey: .engineV2MaxConcurrentByModel)
        try container.encode(engineV2KVBackend, forKey: .engineV2KVBackend)
        try container.encode(engineV2KVBackendByModel, forKey: .engineV2KVBackendByModel)
        try container.encode(engineV2KVQuantization, forKey: .engineV2KVQuantization)
        try container.encode(engineV2KVQuantizationByModel, forKey: .engineV2KVQuantizationByModel)
        try container.encode(engineV2KVCheckpointQuantization, forKey: .engineV2KVCheckpointQuantization)
        try container.encode(engineV2KVCheckpointQuantizationByModel, forKey: .engineV2KVCheckpointQuantizationByModel)
        try container.encode(startupPreload, forKey: .startupPreload)
        try container.encode(preloadModels, forKey: .preloadModels)
        try container.encode(startupPreloadTimeoutSecs, forKey: .startupPreloadTimeoutSecs)
        try container.encode(startupSelftest, forKey: .startupSelftest)
        try container.encode(startupSelftestFailClosed, forKey: .startupSelftestFailClosed)
        try container.encode(mtpMode, forKey: .mtpMode)
        try container.encodeIfPresent(prefillDeadlineMode, forKey: .prefillDeadlineMode)
        try container.encodeIfPresent(mtpDrafterPath, forKey: .mtpDrafterPath)
        try container.encodeIfPresent(mtpAcceptance, forKey: .mtpAcceptance)
        try container.encode(mtpAcceptanceByModel, forKey: .mtpAcceptanceByModel)
        if !qwen4NgramResidencyByModel.isEmpty {
            try container.encode(qwen4NgramResidencyByModel, forKey: .qwen4NgramResidencyByModel)
        }
        if regrowIdleUnload { try container.encode(true, forKey: .regrowIdleUnload) }
    }
}

public struct CoordinatorSettings: Sendable, Equatable, Codable {
    public var url: String
    public var heartbeatIntervalSecs: UInt64
    /// When true, register this machine as private-only: the coordinator serves
    /// it exclusively to the owner's own ("My Machine") requests, never the
    /// public fleet. Set `private_only = true` under `[coordinator]` in config.
    public var privateOnly: Bool

    public init(url: String = BuildEnvironment.current.coordinatorWebSocketURL, heartbeatIntervalSecs: UInt64 = 5, privateOnly: Bool = false) {
        self.url = url
        self.heartbeatIntervalSecs = heartbeatIntervalSecs
        self.privateOnly = privateOnly
    }

    enum CodingKeys: String, CodingKey {
        case url
        case heartbeatIntervalSecs = "heartbeat_interval_secs"
        case privateOnly = "private_only"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decodeIfPresent(String.self, forKey: .url) ?? BuildEnvironment.current.coordinatorWebSocketURL
        self.heartbeatIntervalSecs = try container.decodeIfPresent(UInt64.self, forKey: .heartbeatIntervalSecs) ?? 5
        self.privateOnly = try container.decodeIfPresent(Bool.self, forKey: .privateOnly) ?? false
    }
}

public struct ProviderConfig: Sendable, Equatable, Codable {
    /// Inert saved cluster setup; startup requires a separate explicit
    /// distributed opt-in. Never an approval or serving capacity.
    public var cluster: ClusterConfigurationReference?
    public var provider: ProviderSettings
    public var backend: BackendSettings
    public var coordinator: CoordinatorSettings
    public var schedule: ScheduleConfig?
    public var gemmaOptimizations: GemmaOptimizationSettings
    public var cache: CacheSettings
    /// How this Mac serves its owner (`[local]`). Nil while the section is absent, which keeps today's behaviour.
    public var local: LocalSettings?

    public init(
        provider: ProviderSettings,
        backend: BackendSettings = BackendSettings(),
        coordinator: CoordinatorSettings = CoordinatorSettings(),
        schedule: ScheduleConfig? = nil,
        gemmaOptimizations: GemmaOptimizationSettings = GemmaOptimizationSettings(),
        cache: CacheSettings = CacheSettings(),
        cluster: ClusterConfigurationReference? = nil,
        local: LocalSettings? = nil
    ) {
        self.provider = provider
        self.backend = backend
        self.coordinator = coordinator
        self.schedule = schedule
        self.gemmaOptimizations = gemmaOptimizations
        self.cache = cache
        self.cluster = cluster
        self.local = local
    }

    enum CodingKeys: String, CodingKey {
        case provider
        case backend
        case coordinator
        case schedule
        case gemmaOptimizations = "gemma_optimizations"
        case cache
        case cluster
        case local
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.provider = try container.decodeIfPresent(ProviderSettings.self, forKey: .provider) ?? ProviderSettings(name: BuildEnvironment.current.cliName)
        self.backend = try container.decodeIfPresent(BackendSettings.self, forKey: .backend) ?? BackendSettings()
        self.coordinator = try container.decodeIfPresent(CoordinatorSettings.self, forKey: .coordinator) ?? CoordinatorSettings()
        self.schedule = try container.decodeIfPresent(ScheduleConfig.self, forKey: .schedule)
        self.gemmaOptimizations = try container.decodeIfPresent(
            GemmaOptimizationSettings.self, forKey: .gemmaOptimizations
        ) ?? GemmaOptimizationSettings()
        self.cache = try container.decodeIfPresent(CacheSettings.self, forKey: .cache) ?? CacheSettings()
        try self.cache.validate()
        self.cluster = try container.decodeIfPresent(ClusterConfigurationReference.self, forKey: .cluster)
        self.local = try container.decodeIfPresent(LocalSettings.self, forKey: .local)
    }

    /// Generate a default config based on detected hardware.
    ///
    /// The provider name is derived from the machine model identifier
    /// (e.g. "Mac16,1" -> "darkbloom-mac16-1").
    public static func defaultForHardware(_ hw: HardwareInfo) -> ProviderConfig {
        let name = BuildEnvironment.current.cliName + "-" + hw.machineModel
            .replacingOccurrences(of: ",", with: "-")
            .lowercased()

        return ProviderConfig(
            provider: ProviderSettings(
                name: name,
                memoryReserveGB: 4,
                autoUpdate: true
            ),
            backend: BackendSettings(
                port: 8100,
                model: nil,
                enabledModels: [],
                idleTimeoutMins: 60,
                maxModelSlots: 3
            ),
            coordinator: CoordinatorSettings(
                url: BuildEnvironment.current.coordinatorWebSocketURL,
                heartbeatIntervalSecs: 5
            ),
            schedule: nil
        )
    }
}

// MARK: - File I/O

public enum ConfigError: Error, CustomStringConvertible {
    case cannotDetermineConfigDirectory
    case readFailed(path: String, underlying: Error)
    case writeFailed(path: String, underlying: Error)
    case parseFailed(detail: String)

    public var description: String {
        switch self {
        case .cannotDetermineConfigDirectory:
            return "could not determine config directory"
        case .readFailed(let path, let err):
            return "failed to read config from \(path): \(err)"
        case .writeFailed(let path, let err):
            return "failed to write config to \(path): \(err)"
        case .parseFailed(let detail):
            return "failed to parse config: \(detail)"
        }
    }
}

public enum ConfigManager: Sendable {

    /// Default config file path: `~/.config/darkbloom/provider.toml`.
    public static func defaultConfigPath() throws -> URL {
        defaultConfigPath(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// The same path for another account's home, such as the invoking user
    /// of `sudo darkbloom report`.
    public static func defaultConfigPath(home: URL) -> URL {
        BuildEnvironment.current.configDirectory(home: home)
            .appendingPathComponent("provider.toml")
    }

    /// Load config from a file path.
    ///
    /// This is the production file-loading boundary: a file that EXISTS but
    /// cannot decode throws `ConfigError.parseFailed` (see
    /// ``parseValidating(_:)``) instead of silently falling back to defaults.
    /// Callers that want missing-file leniency check `fileExists` first; only
    /// a NONEXISTENT path defaults (`readFailed` is thrown here, and the
    /// snapshot/`loadDefault` layers substitute defaults in that case).
    public static func load(from path: URL) throws -> ProviderConfig {
        let content: String
        do {
            content = try String(contentsOf: path, encoding: .utf8)
        } catch {
            throw ConfigError.readFailed(path: path.path, underlying: error)
        }
        return try parseValidating(content)
    }

    /// Load config from the default path. Returns default config if file doesn't exist.
    public static func loadDefault() -> ProviderConfig {
        guard let path = try? defaultConfigPath(),
              FileManager.default.fileExists(atPath: path.path),
              let config = try? load(from: path)
        else {
            // Return a minimal default if we can't load
            return ProviderConfig(
                provider: ProviderSettings(name: BuildEnvironment.current.cliName),
                backend: BackendSettings(),
                coordinator: CoordinatorSettings()
            )
        }
        return config
    }

    /// The config at `path`, or the build's defaults when nothing exists at
    /// that path: a new Mac has no provider.toml until its first cluster
    /// setup is saved, and `darkbloom cluster` reads the coordinator (for
    /// Darkbloom's catalog) before that. A file that exists but cannot be read
    /// or decoded still throws, as `load(from:)` does.
    public static func loadOrDefaults(from path: URL) throws -> ProviderConfig {
        var value = stat()
        if lstat(path.path, &value) != 0, errno == ENOENT {
            return ProviderConfig(provider: ProviderSettings(name: "darkbloom"), backend: BackendSettings(),
                                  coordinator: CoordinatorSettings())
        }
        return try load(from: path)
    }

    /// Save config to a file path, creating parent directories as needed. The
    /// file is replaced atomically and owner-only (`ProviderConfigFile`).
    public static func save(_ config: ProviderConfig, to path: URL) throws {
        let dir = path.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true
            )
        } catch {
            throw ConfigError.writeFailed(path: dir.path, underlying: error)
        }

        let toml = serialize(config)
        do {
            try ProviderConfigFile.replace(path, with: Data(toml.utf8))
        } catch {
            throw ConfigError.writeFailed(path: path.path, underlying: error)
        }
    }

    /// Read-modify-write: load config, apply a transform, save it back.
    public static func update(at path: URL, _ transform: (inout ProviderConfig) -> Void) throws {
        var config = try load(from: path)
        transform(&config)
        try save(config, to: path)
    }

    // MARK: - TOML parsing

    /// Parse a TOML string into a ProviderConfig.
    ///
    /// LENIENT, test-facing entry point: ANY decode failure falls back to a
    /// whole-config default, exactly matching historical behavior. Production
    /// file loads must NOT use this — a malformed `[gemma_optimizations]`
    /// entry (e.g. `weighted_r1 = 0` as an integer) would otherwise silently
    /// re-enable the whole default-on optimization stack with zero log. Use
    /// ``parseValidating(_:)`` (via ``load(from:)``) on that path.
    public static func parse(_ content: String) -> ProviderConfig {
        do {
            return try decodeRemembered(content)
        } catch {
            // Fall back to defaults on malformed TOML (matches previous behavior)
            return ProviderConfig(
                provider: ProviderSettings(name: BuildEnvironment.current.cliName),
                backend: BackendSettings(),
                coordinator: CoordinatorSettings()
            )
        }
    }

    /// Parse a TOML string into a ProviderConfig, failing loudly.
    ///
    /// Unlike ``parse(_:)``, any decode failure throws
    /// `ConfigError.parseFailed` carrying the decoder's description, so an
    /// operator who fat-fingers `provider.toml` is told at startup instead of
    /// unknowingly serving on whole-config defaults. Missing / partial content
    /// still decodes with per-key defaults (default-on Gemma stack) — only an
    /// undecodable FILE is rejected.
    public static func parseValidating(_ content: String) throws -> ProviderConfig {
        do {
            return try decodeRemembered(content)
        } catch {
            throw ConfigError.parseFailed(detail: "\(error)")
        }
    }

    /// The cluster service parses `provider.toml` every tick (the member sync reads the saved cache settings). The same
    /// text decodes to the same value, so the last few decoded texts are remembered and only a text not seen recently is
    /// parsed. Failures are not remembered. It was added while TOMLKit 0.6.0 kept every parse in memory (both services
    /// grew about 1 MiB a minute); the copy in `libs/TOMLKit` frees each parse, and remembering still saves the work.
    private static let decodedTexts = RememberedProviderConfigurations(capacity: 8)
    private static func decodeRemembered(_ content: String) throws -> ProviderConfig {
        if let known = decodedTexts.value(for: content) { return known }
        let value = try TOMLDecoder().decode(ProviderConfig.self, from: content)
        decodedTexts.remember(value, for: content)
        return value
    }

    /// Serialize a ProviderConfig to the provider's TOML config format.
    public static func serialize(_ config: ProviderConfig) -> String {
        do {
            return try TOMLEncoder().encode(config)
        } catch {
            // Should never happen with our well-defined types, but return empty
            // string rather than crashing (matches previous graceful behavior).
            return ""
        }
    }
}

/// Whether TOML `content` materially sets `key` inside `[section]`.
///
/// Line-oriented: tracks the current table header and matches `key = ...`
/// assignments. Only needs to be correct for the flat
/// `[section]\nkey = value` shape `ConfigManager.save` serializes (and that
/// operators hand-edit). A miss reads as absent, which is fail-safe for a
/// writer: unsure means WRITE the key, which is idempotent.
public func tomlKeyPresent(_ content: String, section: String, key: String) -> Bool {
    var inSection = false
    for rawLine in content.split(separator: "\n", omittingEmptySubsequences: false) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("[") {
            inSection = line == "[\(section)]"
            continue
        }
        guard inSection, !line.hasPrefix("#"),
              let eqIndex = line.firstIndex(of: "=") else { continue }
        let name = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
        if name == key { return true }
    }
    return false
}

/// The last `capacity` provider configuration texts and what they decoded to, most recent first.
final class RememberedProviderConfigurations: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var entries: [(text: String, value: ProviderConfig)] = []
    init(capacity: Int) { self.capacity = max(1, capacity) }
    func value(for text: String) -> ProviderConfig? {
        lock.withLock {
            guard let index = entries.firstIndex(where: { $0.text == text }) else { return nil }
            let entry = entries.remove(at: index); entries.insert(entry, at: 0)
            return entry.value
        }
    }
    func remember(_ value: ProviderConfig, for text: String) {
        lock.withLock {
            entries.removeAll { $0.text == text }
            entries.insert((text, value), at: 0)
            if entries.count > capacity { entries.removeLast(entries.count - capacity) }
        }
    }
}
