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
            || modelType == "qwen4_moe" || modelType == "qwen4_moe_text"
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
            // Restore only an owned build's full tower with its exact pinned
            // geometry. Bare text types, unknown identities, another build's
            // declaration and missing/true text-only overlays stay cold for
            // media; retaining tensors alone does not qualify a checkpoint.
            guard let build = Qwen4ModelIdentity.build(for: modelID),
                (configuration["model_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == build.modelType,
                let overlay = configuration["language_model_only"] as? NSNumber,
                CFGetTypeID(overlay) == CFBooleanGetTypeID(), !overlay.boolValue,
                let vision = configuration["vision_config"] as? [String: Any],
                let text = configuration["text_config"] as? [String: Any]
            else { return false }
            return Qwen4NativeVisionGeometry(build).matches(text: text, vision: vision)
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

/// The exact text and vision tower geometry each owned native Qwen4 build
/// declares. Media is served only for a checkpoint that matches its build.
struct Qwen4NativeVisionGeometry: Equatable {
    let textHiddenSize: Int
    let textLayers: Int
    let visionModelType: String
    let visionOutHiddenSize: Int

    /// Shared by both builds: a 27-block, 1,152-wide, 16-head tower with
    /// 16 px patches, 2x2 merge, temporal pairs, tanh GELU and no deepstack.
    static let depth = 27
    static let visionHiddenSize = 1_152
    static let heads = 16
    static let patchSize = 16
    static let spatialMergeSize = 2
    static let temporalPatchSize = 2
    static let activation = "gelu_pytorch_tanh"

    init(_ build: Qwen4ModelIdentity.Build) {
        switch build {
        case .flashNext:
            self.init(textHiddenSize: 2_560, textLayers: 48, visionModelType: "qwen4_exp",
                      visionOutHiddenSize: 2_560)
        case .qwen4MoE35BA3B:
            self.init(textHiddenSize: 2_048, textLayers: 40, visionModelType: "qwen4_moe_vision",
                      visionOutHiddenSize: 2_048)
        }
    }

    init(textHiddenSize: Int, textLayers: Int, visionModelType: String, visionOutHiddenSize: Int) {
        self.textHiddenSize = textHiddenSize
        self.textLayers = textLayers
        self.visionModelType = visionModelType
        self.visionOutHiddenSize = visionOutHiddenSize
    }

    func matches(text: [String: Any], vision: [String: Any]) -> Bool {
        guard vision["model_type"] as? String == visionModelType,
            vision["hidden_act"] as? String == Self.activation,
            text["hidden_size"] as? Int == textHiddenSize,
            text["num_hidden_layers"] as? Int == textLayers,
            vision["depth"] as? Int == Self.depth,
            vision["hidden_size"] as? Int == Self.visionHiddenSize,
            vision["num_heads"] as? Int == Self.heads,
            vision["out_hidden_size"] as? Int == visionOutHiddenSize,
            vision["patch_size"] as? Int == Self.patchSize,
            vision["spatial_merge_size"] as? Int == Self.spatialMergeSize,
            vision["temporal_patch_size"] as? Int == Self.temporalPatchSize,
            let deepstack = vision["deepstack_visual_indexes"] as? [Any], deepstack.isEmpty
        else { return false }
        return true
    }
}
