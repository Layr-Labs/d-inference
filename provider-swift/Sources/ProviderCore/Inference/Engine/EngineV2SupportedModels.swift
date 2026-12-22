// Copyright © 2026 Eigen Labs.
//
// Architecture-derived supported set for the v2 engine (v0.7.5 fail-loud).
//
// v0.7.5 serves EVERYTHING through ContinuousBatchingV2 — there is no
// legacy fallback — so a model is advertised to the coordinator ONLY when
// its family has a CBv2 adapter. This predicate is the scan/advertise-time
// mirror of the `EngineV2Factory.ProductionModelAdapter` family dispatch, keyed on the
// `model_type` string config.json declares (the value
// `ModelScanner.parseModelInfo` stamps on `ModelInfo`):
//
//   * `gpt_oss`       — GPT-OSS (GPTOSSModel)
//   * `gemma4`        — Gemma 4 VLM wrapper, serving through its directly
//                       owned text tower plus vision prefill
//   * `gemma4_text`   — Gemma 4 text target
//   * `qwen3_5`       — dense Qwen 3.5/3.8 VLM target with recurrent state
//   * `qwen3_5_moe`   — Qwen 3.5/3.6 MoE VLM target with recurrent state
//   * `qwen3_vl_moe`  — Qwen3-VL MoE wrapper, served directly through its
//                       CBv2 language-model adapter and vision prefill
//   * `inkling2_loop` — Inkling 2 Mini, `Inkling2Model` / `Inkling2VLM`; the
//                       exact type spelling, paged KV only.
//   * `qwen4_exp`, `qwen4_exp_text` — native Flash-Next target architecture;
//                       automatic paging/cache policy is separately scoped
//   * `qwen4_moe`, `qwen4_moe_text` — Qwen4-35B-A3B on the same native Qwen4
//                       stack; automatic policy follows `Qwen4ModelIdentity`
//
//   * `mimo_v2`      — strict native MiMo root bundle and owned media load;
//                       artifact/sidecar validity and per-request bounds remain
//                       mandatory; this does not activate automatic MTP.
//   * `glm5_next`    — only the exact coordinator catalog build
//                       (`GLM5NextCoordinatorServing.catalogModelID`); its load
//                       still requires the catalog identity, hardware gate and
//                       embedded MTP. The local download stays local-only.
//   * `muse_glimmer` — only the exact identities of `MuseGlimmerModelPolicy`
//                       (the catalog id and the pinned NVIDIA download),
//                       staged by `MuseGlimmerServingLoad` and served text
//                       only on paged KV; the type alone stays unsupported.
//   * `nemotron_h_omni` — only the exact registry id
//                       `NemotronSuperServingPolicy.modelID`, served by the
//                       managed Super load; the type alone stays unsupported.
//
// Everything else (gemma3, dense/other qwen families, llama, …) is
// dropped from the advertised set at startup and at prefetch-verify time
// (WARN log), so the coordinator never routes to it. A load request for an
// unsupported id (stale catalog) then fails the advertised-set guard in
// `ensureModelLoaded` → 404 via `loadErrorStatusCode`, never a silent
// degrade. Any change to the `ProductionModelAdapter` family dispatch MUST be
// reflected here.

import Foundation
import ProviderCoreFoundation

public enum EngineV2SupportedModels {
    public static let bonsai2ModelID = "prism-ml/Ternary-Bonsai-2-27B-mlx-2bit"
    public static func isBonsai2ListingModelID(_ id: String?) -> Bool {
        switch id {
        case bonsai2ModelID, "EigenLabs/Ternary-Bonsai-2-27B-MLX-2bit", "ternary-bonsai-2-27b": true
        default: false
        }
    }
    public static let nemotron35LightningModelID =
        "mlx-community/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-4bit"
    public static let nemotron35LightningMTPModelID =
        "EigenLabs/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-MLX-4bit-mtp"
    public static let nemotron35LightningRegistryModelID = "nvidia-nemotron-3.5-lightning"
    /// Concrete build ids behind the public `nvidia-nemotron-3.5-lightning`
    /// name during the mixed-precision rollout (takeover alias): the
    /// Mamba/attention-Q8 build and the pre-positioned rollback copy of the
    /// 4-bit build. Both carry the same checkpoint contract as the listing.
    public static let nemotron35LightningHybrid8BuildID = "nvidia-nemotron-3.5-lightning-hybrid8"
    public static let nemotron35LightningRollback4bitBuildID = "nvidia-nemotron-3.5-lightning-4bit-r1"

    public static func isNemotron35ListingModelID(_ modelID: String?) -> Bool {
        switch modelID {
        case nemotron35LightningModelID, nemotron35LightningMTPModelID,
            nemotron35LightningRegistryModelID,
            nemotron35LightningHybrid8BuildID, nemotron35LightningRollback4bitBuildID:
            return true
        default:
            return false
        }
    }

    /// Exact qualified native Qwen4 IDs (`Qwen4ModelIdentity.build(for:)`:
    /// Flash-Next and Qwen4-35B-A3B), not a family-name or substring grant.
    /// Loaded artifact/capability checks still apply to paging and prefix reuse.
    public static func isQwen4ExpListingModelID(_ modelID: String?) -> Bool {
        Qwen4SupportPolicy.isOwnedModelID(modelID)
    }

    /// Nano and Lightning share a model_type but have different checkpoint
    /// contracts. Only the selected Lightning artifact is onboarded here.
    /// Super is the exact registry id with the canonical declaration; the
    /// scanner withholds that id unless its config and index are pinned.
    public static func isSupported(model: ModelInfo) -> Bool {
        if model.modelType == "glm5_next" {
            return model.id == GLM5NextCoordinatorServing.catalogModelID
        }
        switch normalized(model.modelType) {
        case "nemotron_h": return isNemotron35ListingModelID(model.id)
        case MuseGlimmerModelPolicy.modelType:
            return MuseGlimmerModelPolicy.enabled && MuseGlimmerModelPolicy.matches(modelId: model.id, modelType: model.modelType)
        case NemotronSuperServingPolicy.modelType:
            return NemotronSuperServingPolicy.isServingIdentity(modelID: model.id, modelType: model.modelType)
        default: return isSupported(modelType: model.modelType)
        }
    }
    /// Exact config namespaces registered by the official Gemma 4 target
    /// factories. Keep this closed: assistant checkpoints intentionally share
    /// the `gemma4` prefix and must never become advertised chat targets.
    private static let gemma4TargetTypes: Set<String> = ["gemma4", "gemma4_text"]

    static func isGemma4Target(modelType: String?) -> Bool {
        guard let raw = normalized(modelType) else { return false }
        return gemma4TargetTypes.contains(raw)
    }

    /// Whether the v2 engine can serve this `model_type` (config.json).
    /// nil/unknown types are unsupported — fail closed.
    public static func isSupported(modelType: String?) -> Bool {
        guard let type = ServedModelType(normalizing: modelType) else { return false }
        // No `default:`: a new served type fails to build until it is admitted or refused here.
        switch type {
        case .gptOSS, .gemma4, .gemma4Text, .diffusionGemma, .qwen35, .qwen35MoE, .qwen3VLMoE,
            .qwen4Exp, .qwen4ExpText, .qwen4MoE, .qwen4MoEText, .prismHadamardQwen35:
            return true
        // MiMo has an explicit strict native loader, not generic registry
        // fallback. Its dispatch requires the exact canonical declaration.
        // Flint is admitted only as declared too.
        case .inkling2:
            return Inkling2ModelIdentity.isNativeType(modelType)
        case .mimoV2, .flint:
            return modelType == type.rawValue
        // Admitted by model id only (`isSupported(model:)`): the type alone
        // stays unsupported.
        case .glm5Next, .nemotronH, .nemotronHOmni:
            return false
        }
    }

    /// Split an advertised-model list into (supported, unsupported) by the
    /// predicate above. Order-preserving; pure, for scan-time gating + tests.
    public static func partition(
        _ models: [ModelInfo]
    ) -> (supported: [ModelInfo], unsupported: [ModelInfo]) {
        var supported: [ModelInfo] = []
        var unsupported: [ModelInfo] = []
        for model in models {
            if isSupported(model: model) {
                supported.append(model)
            } else {
                unsupported.append(model)
            }
        }
        return (supported, unsupported)
    }

    /// A `model_type` lowercased and without surrounding whitespace; nil for
    /// none or an empty one.
    static func normalized(_ modelType: String?) -> String? {
        guard let raw = modelType?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(), !raw.isEmpty
        else { return nil }
        return raw
    }
}
