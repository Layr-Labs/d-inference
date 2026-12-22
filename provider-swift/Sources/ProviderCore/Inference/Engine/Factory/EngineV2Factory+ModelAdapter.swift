// Copyright © 2026 Eigen Labs.
// Resolve serving modules and their model-owned CBv2 metadata/cache hooks.

import MLXLLM
import MLXLMCommon
import MLXVLM

extension EngineV2Factory {
    /// Keep the loaded module's identity: Gemma VLM serves its owned text tower;
    /// Qwen3-VL serves through its wrapper to retain vision and DeepStack state.
    static func directServingModel(
        model: any LanguageModel, isVLM: Bool
    ) throws -> any LanguageModel {
        // GLM's root remains the serving owner even for text-only requests. Its
        // original text tower is selected by the adapter without dropping vision.
        if model is GLM5NextModel || model is GLM5NextProtectedModel { return model }
        guard isVLM else { return model }
        if model is MLXVLM.Qwen3VL || model is MLXVLM.Qwen4Exp || model is MLXVLM.PrismHadamardQwen35
            || model is MLXVLM.Inkling2VLM { return model }
        guard let gemma4 = model as? MLXVLM.Gemma4 else {
            throw EngineV2ProductionError.unsupportedModel(
                String(describing: type(of: model)))
        }
        return gemma4.textModel
    }

    /// Metadata seam for model diagnostics; unsupported families return nil.
    static func cbv2LayerKinds(model: any LanguageModel) -> [CBv2LayerKind]? {
        ProductionModelAdapter(model: model)?.layerKinds
    }

    static func glm5NextTarget(model: any LanguageModel) -> GLM5NextTextModel? {
        (model as? GLM5NextTextModel) ?? (model as? GLM5NextModel)?.textTower
            ?? (model as? GLM5NextProtectedModel)?.root.textTower
    }

    /// One family dispatch supplies both backend metadata and cache construction.
    /// Cache creation stays lazy; GPT-OSS primes its sinks probe only there,
    /// after weights have loaded, and Gemma retains its compatibility check.
    /// `NemotronSuperRecurrentAdapter` and `NemotronSuperMTPTextTarget` are
    /// dispatch-only: only `NemotronSuperLocalBridgeBuilder` constructs them,
    /// for its own owner, and they are never advertised. The generic
    /// `NemotronHModel` is not dispatched.
    struct ProductionModelAdapter {
        let layerKinds: [CBv2LayerKind]
        let modelCapabilities: CBv2ModelCapabilities
        let newCaches:
            ((Int, CBv2LayerKind) -> any CBv2AttendingLayerCache)
                throws -> [any CBv2AttendingLayerCache]

        init?(model: any LanguageModel) {
            // Every GLM serving identity (text tower, root, protected model)
            // describes and allocates through its one original text tower.
            if let glm = EngineV2Factory.glm5NextTarget(model: model) {
                layerKinds = glm.cbv2LayerKinds
                modelCapabilities = glm.cbv2Capabilities
                newCaches = { make in try glm.newCacheV2(makeLayerCache: make) }
                return
            }
            switch model {
            case let flint as FlintModel:
                layerKinds = flint.cbv2LayerKinds
                modelCapabilities = .attentionOnly
                newCaches = { make in try flint.newCacheV2(makeLayerCache: make) }
            case let glimmer as MuseGlimmerTextModel:
                // Its capabilities require paged KV: it has no contiguous form.
                layerKinds = glimmer.cbv2LayerKinds
                modelCapabilities = glimmer.cbv2Capabilities
                newCaches = { make in try glimmer.newCacheV2(makeLayerCache: make) }
            case let gemma as Gemma4TextModel:
                layerKinds = gemma.cbv2LayerKinds
                modelCapabilities = .attentionOnly
                newCaches = { make in try gemma.newCacheV2(makeLayerCache: make) }
            case let gptoss as GPTOSSModel:
                layerKinds = gptoss.cbv2LayerKinds
                modelCapabilities = .attentionOnly
                newCaches = { make in gptoss.newCacheV2(makeLayerCache: make) }
            case let qwen as Qwen35Model:
                layerKinds = qwen.cbv2LayerKinds
                modelCapabilities = qwen.cbv2Capabilities
                newCaches = { make in qwen.newCacheV2(makeLayerCache: make) }
            case let prism as MLXVLM.PrismHadamardQwen35:
                layerKinds = prism.cbv2LayerKinds
                modelCapabilities = prism.cbv2Capabilities
                newCaches = { make in try prism.newCacheV2(makeLayerCache: make) }
            case let qwen as MLXVLM.Qwen3VL:
                layerKinds = qwen.cbv2LayerKinds
                modelCapabilities = qwen.cbv2Capabilities
                newCaches = { make in qwen.newCacheV2(makeLayerCache: make) }
            case let superAdapter as NemotronSuperRecurrentAdapter:
                layerKinds = superAdapter.cbv2LayerKinds
                modelCapabilities = superAdapter.cbv2Capabilities
                newCaches = { make in try superAdapter.newCacheV2(makeLayerCache: make) }
            case let superTarget as NemotronSuperMTPTextTarget:
                // Opt-in text speculation target over that same Super adapter.
                layerKinds = superTarget.cbv2LayerKinds
                modelCapabilities = superTarget.cbv2Capabilities
                newCaches = { make in try superTarget.newCacheV2(makeLayerCache: make) }
            case let nemotron as NemotronH35Model:
                layerKinds = nemotron.cbv2LayerKinds
                modelCapabilities = nemotron.cbv2Capabilities
                newCaches = { make in nemotron.newCacheV2(makeLayerCache: make) }
            case let qwen as Qwen4ExpModel:
                layerKinds = qwen.cbv2LayerKinds
                modelCapabilities = qwen.cbv2Capabilities
                newCaches = { make in qwen.newCacheV2(makeLayerCache: make) }
            case let qwen as Qwen4ExpTextModel:
                layerKinds = qwen.cbv2LayerKinds
                modelCapabilities = qwen.cbv2Capabilities
                newCaches = { make in qwen.newCacheV2(makeLayerCache: make) }
            case let qwen as MLXVLM.Qwen4Exp:
                layerKinds = qwen.cbv2LayerKinds
                modelCapabilities = qwen.cbv2Capabilities
                newCaches = { make in qwen.newCacheV2(makeLayerCache: make) }
            case let inkling as MLXVLM.Inkling2VLM:
                // The VLM wrapper forwards every CBv2 conformance of its tower.
                layerKinds = inkling.cbv2LayerKinds
                modelCapabilities = inkling.cbv2Capabilities
                newCaches = { make in try inkling.newCacheV2(makeLayerCache: make) }
            case let inkling as Inkling2Model:
                // One slot per layer application of the looped tower: 8 full,
                // 40 sliding-1024, each with its short-convolution state.
                layerKinds = inkling.cbv2LayerKinds
                modelCapabilities = inkling.cbv2Capabilities
                newCaches = { make in try inkling.newCacheV2(makeLayerCache: make) }
            default:
                return nil
            }
        }
    }
}
