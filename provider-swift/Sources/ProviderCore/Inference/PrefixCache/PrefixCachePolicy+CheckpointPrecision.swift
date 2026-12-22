// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

extension PrefixCachePolicy {
    /// Exact artifacts whose complete checkpoints default to native precision:
    /// GPT-OSS 20B/120B, GLM-5.3-Flash and the Bonsai 2 27B and 9B listings. Under
    /// the provider-wide `balanced` default their older attention rows (GLM:
    /// its latent rows) are stored at 4 bits, so a cache hit restored
    /// approximate state and moved answers off the cold ones; native restores
    /// continue the cold prefill (GLM's text). Gemma 4 26B QAT keeps the
    /// global setting until its larger native files (×2.3) are measured
    /// against the disk budgets of the Macs that serve its hits. Other builds
    /// and aliases keep the global setting too. Nemotron Super has its own
    /// default (`NemotronSuperLocalPrefixCache.checkpointPrecision`) and
    /// Lightning the SDK's (`PagedKVQuantizationPolicy.nativeCheckpointModelTypes`).
    static func defaultsToNativeCheckpoints(modelId: String) -> Bool {
        switch modelId {
        case "gpt-oss-20b", "gpt-oss-120b":
            return true
        default:
            return GLM5NextCoordinatorServing.isManagedModelID(modelId)
                || EngineV2SupportedModels.isBonsai2ListingModelID(modelId)
                || Bonsai9BModelPolicy.matchesModelID(modelId)
        }
    }

    /// The precision a slot's complete checkpoints are encoded at: the
    /// process switch, then the operator's per-model setting, then the global
    /// setting, then the purpose's default (`PagedKVQuantizationPolicy.resolve`).
    /// For `defaultsToNativeCheckpoints` artifacts native is the per-model
    /// default beneath the operator's own entry, so the global setting, which
    /// a saved provider.toml spells out as `balanced`, does not apply to them.
    /// Muse Glimmer ignores the global setting too and defaults to native
    /// (`EngineV2KVQuantizationPolicy.resolveProviderCheckpoint`).
    static func checkpointPrecision(
        modelId: String, modelType: String?, global: String, byModel: [String: String],
        environment: [String: String]
    ) throws -> EngineV2KVQuantizationSelection {
        let byModel = environment["DARKBLOOM_NATIVE_CHECKPOINT_DEFAULTS"] != "0" && defaultsToNativeCheckpoints(modelId: modelId)
            ? [modelId: EngineV2KVQuantizationSelection.native.rawValue].merging(byModel) { $1 }
            : byModel
        return try EngineV2KVQuantizationPolicy.resolveProviderCheckpoint(
            modelType: modelType, global: global, byModel: byModel, modelID: modelId,
            environment: environment)
    }
}
