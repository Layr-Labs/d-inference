// Copyright © 2026 Eigen Labs.
import Foundation
import ProviderCoreFoundation

extension PrefixCachePolicy {
    /// Unset uses the model SSD default; an affirmative value opts in.
    /// A non-affirmative nonempty value disables resident L1 and SSD L2.
    static let environmentFlag = "DARKBLOOM_PREFIX_CACHE"

    static let memoryEnvironmentFlag = "DARKBLOOM_PREFIX_CACHE_MEMORY"

    static let mimoCompletePrefixEnvironmentFlag = "DARKBLOOM_MIMO_COMPLETE_PREFIX"

    // MARK: - Gate

    /// Raw global kill-switch state, also used by explicit resident/diagnostic
    /// modes. SSD construction and load hashing must use the model-scoped
    /// gate below; this alone does not grant default SSD eligibility.
    static func isGloballyEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environmentEnabled(environment[environmentFlag], defaultValue: true)
    }

    /// Default SSD activation is separate from backend selection. Only these
    /// exact Qwen, Gemma QAT, GPT-OSS 20B, Nemotron Lightning, Bonsai 2, MiMo,
    /// exact GLM-5.3-Flash and managed Nemotron Super artifacts default on
    /// (Super's own load plan and builder choose between its SSD checkpoints
    /// and its resident bank); an affirmative global flag
    /// opts other models into their existing capability/identity gates. This
    /// keeps offline cache comparisons available without enabling other artifacts
    /// merely because their attention backend defaults to paged.
    static func isEnabled(
        modelId: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        var defaultEnabled = EngineV2SupportedModels.isNemotron35ListingModelID(modelId)
            || EngineV2SupportedModels.isQwen4ExpListingModelID(modelId)
            || EngineV2SupportedModels.isBonsai2ListingModelID(modelId)
            || Bonsai9BModelPolicy.matchesModelID(modelId)
            || isMiMoDefaultModel(modelId)
            || isGLM5NextDefaultModel(modelId)
            || modelId == NemotronSuperServingPolicy.modelID
            || Inkling2ModelIdentity.isServedModelID(modelId)
        switch modelId {
        case "Qwen3.5-9B", "qwen3.5-35b-a3b", "qwen3.6-35b-a3b-vl-mtp-mxfp8",
            "EigenLabs/Qwen3.8-27B-4bit-mtp", "gemma-4-26b-qat-4bit", "gpt-oss-20b":
            defaultEnabled = true
        default:
            break
        }
        return environmentEnabled(environment[environmentFlag], defaultValue: defaultEnabled)
    }

    /// Only the registered native artifact and its exact download identity
    /// default on. This policy never grants native capability or changes the
    /// selected KV backend; the loaded SDK owner must still issue the profile.
    private static func isMiMoDefaultModel(_ modelId: String) -> Bool {
        switch modelId {
        case "mimo-v2.6-flash-mopd", "EigenLabs/MiMo-V2.6-Flash-MOPD-MLX-4bit-mtp":
            return true
        default:
            return false
        }
    }

    /// GLM has no listing alias: the exact coordinator catalog build and the
    /// exact local qualification download. This grants no capability; the
    /// protected native tuple must still issue the full-state profile, and the
    /// target-only benchmark loader pins the cache off.
    private static func isGLM5NextDefaultModel(_ modelId: String) -> Bool {
        GLM5NextCoordinatorServing.isManagedModelID(modelId)
    }

    /// Empty/unset uses the exact-model default, including when launchd omits
    /// an empty override. Nonempty values retain the existing exact-1 opt-in;
    /// every other value disables. The global cache kill switch always wins.
    static func isMiMoCompletePrefixEnabled(
        modelId: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let requested: Bool
        if let value = environment[mimoCompletePrefixEnvironmentFlag],
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            requested = value == "1"
        } else {
            requested = isMiMoDefaultModel(modelId)
        }
        return requested && isEnabled(modelId: modelId, environment: environment)
    }

    /// Whether the operator explicitly set `DARKBLOOM_PREFIX_CACHE_MEMORY` to a
    /// non-empty value (distinct from the default-ON state when unset).
    static func hasExplicitMemoryOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !(environment[memoryEnvironmentFlag]?
            .trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }

    /// Explicit opt-in gate for models whose resident RAM bank replaces durable
    /// SSD checkpoints rather than layering L1 ahead of SSD L2 (e.g. Nemotron
    /// Super's 16 GiB bank): returns true only when `DARKBLOOM_PREFIX_CACHE_MEMORY`
    /// is explicitly affirmative and the global cache switch is not disabled.
    static func isExplicitMemoryEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isGloballyEnabled(environment: environment)
            && environmentEnabled(environment[memoryEnvironmentFlag], defaultValue: false)
    }

    /// Resident L1 RAM prefix caching defaults ON when the global cache switch
    /// is enabled, covering both copy-free paged resident blocks and the
    /// recurrent RAM bank (keeping `DARKBLOOM_PREFIX_CACHE_MEMORY=0` as kill
    /// switch). Keeping this unified gate on ensures `MemoryOnlyPrefixCachePolicy`
    /// withholds its RAM-only tier when resident L1 is active, so `memory_only`
    /// (ZDR) requests run with prefix caching disabled and never enter shared
    /// resident L1 pages or banks.
    static func isMemoryEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        isGloballyEnabled(environment: environment)
            && environmentEnabled(environment[memoryEnvironmentFlag], defaultValue: true)
    }

    /// Model-scoped resident L1 gate for the copy-free unified paged block
    /// index (`residentConfig`). An explicit `DARKBLOOM_PREFIX_CACHE_MEMORY`
    /// value always wins (subject to `isGloballyEnabled`); when unset or empty,
    /// resident L1 defaults ON for qualified unified paged release models
    /// (`isEnabled(modelId:environment:)` or `.paged` auto backend policy) and
    /// stays off for unqualified/unknown artifacts unless explicitly opted in.
    static func isMemoryEnabled(
        modelId: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isGloballyEnabled(environment: environment) else { return false }
        if let raw = environment[memoryEnvironmentFlag]?
            .trimmingCharacters(in: .whitespaces).lowercased(),
            !raw.isEmpty
        {
            return ["1", "true", "yes", "on"].contains(raw)
        }
        return isEnabled(modelId: modelId, environment: environment)
            || EngineV2KVBackendPolicy.preferredBackend(selection: .auto, modelID: modelId) == .paged
    }

    private static func environmentEnabled(_ value: String?, defaultValue: Bool) -> Bool {
        guard let raw = value?.trimmingCharacters(in: .whitespaces).lowercased(),
            !raw.isEmpty else { return defaultValue }
        return ["1", "true", "yes", "on"].contains(raw)
    }

}
