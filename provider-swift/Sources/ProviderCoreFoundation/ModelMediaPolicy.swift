import Foundation
import CoreFoundation

/// Media capability is a serving policy, not a consequence of retaining a
/// vision configuration or its tensors in a checkpoint. Keep this pure so
/// discovery and template validation can share it without importing MLX.
public enum ModelMediaPolicy {
    public static let ownedQwen4ModelID = Qwen4ModelIdentity.legacyModelID
    /// Registry id of the one Nemotron 3.5 Super VL artifact served natively.
    public static let nemotronSuperModelID = "nvidia-nemotron-3.5-super"
    /// Its exact `config.json` `model_type`.
    public static let nemotronSuperModelType = "nemotron_h_omni"

    public static func isNativeQwen4Type(_ modelType: String?) -> Bool {
        guard let modelType = modelType?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return false }
        return modelType == "qwen4_exp" || modelType == "qwen4_exp_text"
    }

    public static func advertisesMedia(_ configuration: [String: Any], modelID: String? = nil) -> Bool {
        // Only the managed native owner of the exact registry id serves image
        // and video input; discovery further requires its pinned
        // configuration. Other ids, aliases and spellings of the architecture
        // stay text-only.
        if (configuration["model_type"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == nemotronSuperModelType {
            return configuration["model_type"] as? String == nemotronSuperModelType
                && modelID == nemotronSuperModelID
                && configuration["language_model_only"] as? Bool != true
                && configuration["vision_config"] is [String: Any]
        }
        // Inkling 2 Mini serves images through its own tower only with its
        // exact native declaration; any other spelling of the type stays text.
        if (configuration["model_type"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == Inkling2ModelIdentity.modelType {
            return Inkling2ModelIdentity.declaresNativeVision(configuration)
        }
        if configuration["model_type"] as? String == "diffusion_gemma_text" { return false }
        if configuration["model_type"] as? String == "diffusion_gemma" {
            guard configuration["language_model_only"] as? Bool != true,
                let vision = configuration["vision_config"] as? [String: Any],
                let text = configuration["text_config"] as? [String: Any]
            else { return false }
            return vision["model_type"] as? String == "gemma4_vision"
                && text["model_type"] as? String == "diffusion_gemma_text"
        }
        if isNativeQwen4Type(configuration["model_type"] as? String) {
            // Restore only the owned full Flash-Next tower. Bare text types,
            // unknown identities, and missing/true text-only overlays stay cold
            // for media; retaining tensors alone does not qualify a checkpoint.
            guard Qwen4ModelIdentity.isQualified(modelID),
                (configuration["model_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "qwen4_exp",
                let overlay = configuration["language_model_only"] as? NSNumber,
                CFGetTypeID(overlay) == CFBooleanGetTypeID(), !overlay.boolValue,
                let vision = configuration["vision_config"] as? [String: Any],
                let text = configuration["text_config"] as? [String: Any],
                vision["model_type"] as? String == "qwen4_exp",
                vision["hidden_act"] as? String == "gelu_pytorch_tanh",
                text["hidden_size"] as? Int == 2560,
                text["num_hidden_layers"] as? Int == 48,
                vision["depth"] as? Int == 27,
                vision["hidden_size"] as? Int == 1152,
                vision["num_heads"] as? Int == 16,
                vision["out_hidden_size"] as? Int == 2560,
                vision["patch_size"] as? Int == 16,
                vision["spatial_merge_size"] as? Int == 2,
                vision["temporal_patch_size"] as? Int == 2,
                let deepstack = vision["deepstack_visual_indexes"] as? [Any], deepstack.isEmpty
            else { return false }
            return true
        }
        // Muse Glimmer's slot is a text slot: its images ride the text route's
        // own prompt and stream, not the generic VLM path, so its retained
        // `vision_config` never selects that path. Its image advertisement is
        // `MuseGlimmerVisionPolicy`'s, decided at discovery.
        if MuseGlimmerModelPolicy.isModelType(configuration["model_type"] as? String) { return false }
        guard configuration["language_model_only"] as? Bool != true else { return false }
        return configuration["vision_config"] != nil
    }

    /// Whether a model that serves media also takes video. Every media family
    /// does except Inkling 2, whose model and template take still images only.
    public static func advertisesVideo(_ configuration: [String: Any], modelID: String? = nil) -> Bool {
        guard advertisesMedia(configuration, modelID: modelID) else { return false }
        return (configuration["model_type"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != Inkling2ModelIdentity.modelType
    }
}
