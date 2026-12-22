// Copyright © 2026 Eigen Labs.
//
// Shared checkpoint → `ModelContainer` loading (v0.7.5 one-engine).
//
// Both slot owners (`ProviderLoop.ensureModelLoaded` and the standalone
// server's lazy load) share architecture-aware factory selection. Native
// Qwen4 uses its full VLM factory only for the qualified owned multimodal
// declaration; text overlays and unqualified identities retain the text factory.

import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM
import ProviderCoreFoundation

enum ModelContainerLoading {
    /// `productionServes`: outside production's build, why no model loads on this Mac now (`ClusterGPUHold`); tests
    /// stand in.
    static func loadServingContainer(from directory: URL, modelID: String? = nil,
                                     nativeMiMoLoad: MiMoV26ServingLoad? = nil,
                                     nativeGLM5Load: GLM5NextManagedLoad? = nil,
                                     verifiedArtifacts: VerifiedModelArtifacts? = nil,
                                     requireVerifiedArtifacts: Bool = false,
                                     productionServes: () -> String? = { ClusterGPUHold.productionServesHere() })
        async throws -> ProviderModelContainer {
        try FlashNextLoadRefusal.check(modelID)
        // No model of a build other than production's loads beside production serving on this Mac: two models don't
        // fit one Mac's memory, and production wins. Its slot owner reports a transient refusal (503 to the coordinator).
        if let reason = productionServes() { throw InferenceError.modelLoadFailed(reason) }
        if requireVerifiedArtifacts, verifiedArtifacts == nil {
            throw VerifiedModelArtifacts.Failure.unverifiedDiskLoadForbidden
        }
        let tokenizerLoader = LocalTokenizerLoader(
            verifiedArtifacts: verifiedArtifacts, requireVerifiedArtifacts: requireVerifiedArtifacts)
        if let nativeGLM5Load {
            guard nativeMiMoLoad == nil,
                directory.standardizedFileURL == nativeGLM5Load.plan.weights.directory,
                modelID == nil || modelID == nativeGLM5Load.plan.weights.catalog.id else {
                throw GLM5NextManagedLoadError.identityMismatch
            }
            return try await nativeGLM5Load.load(tokenizerLoader: tokenizerLoader)
        }
        if let nativeMiMoLoad {
            guard directory.resolvingSymlinksInPath().standardizedFileURL == nativeMiMoLoad.plan.canonicalRoot else {
                throw MiMoV26ServingLoadError.nativeOwnerMismatch
            }
            try nativeMiMoLoad.recheck()
            return try await nativeMiMoLoad.load(tokenizerLoader: tokenizerLoader)
        }
        let data = try configurationBytes(
            at: directory, verifiedArtifacts: verifiedArtifacts, required: requireVerifiedArtifacts)
        let base = try JSONDecoder().decode(BaseConfiguration.self, from: data)
        if base.modelType == "mimo_v2" {
            throw MiMoV26ServingLoadError.managedLoadRequired
        }
        if GLM5NextPromptPolicy.applies(modelType: base.modelType) {
            throw GLM5NextManagedLoadError.managedLoadRequired
        }
        // No generic factory builds the ModelOpt NVFP4/FP8 Super owner.
        if base.modelType == NemotronSuperServingPolicy.modelType {
            throw NemotronSuperSlotError.managedLoadRequired
        }
        if base.modelType == "diffusion_gemma" {
            return .diffusion(try await DiffusionGemmaModelFactory.shared.loadContainer(
                from: directory, using: tokenizerLoader))
        }
        return .autoregressive(try await loadContainer(
            from: directory, modelID: modelID, verifiedArtifacts: verifiedArtifacts,
            requireVerifiedArtifacts: requireVerifiedArtifacts))
    }

    private static func configurationBytes(
        at directory: URL, verifiedArtifacts: VerifiedModelArtifacts?, required: Bool
    ) throws -> Data {
        if let verifiedArtifacts {
            try verifiedArtifacts.verifyDigests()
            _ = try verifiedArtifacts.bytes(for: "preprocessor_config.json")
            return try verifiedArtifacts.requiredBytes(for: "config.json")
        }
        guard !required else { throw VerifiedModelArtifacts.Failure.unverifiedDiskLoadForbidden }
        return try Data(contentsOf: directory.appendingPathComponent("config.json"))
    }

    enum FactorySelection: Equatable {
        case text
        case vision
        case nativeMiMo
    }

    /// Architecture selection is explicit, separate from media advertisement.
    /// Qwen4 text models filter vision keys before evaluation. The qualified
    /// VLM wrapper instead retains its tower using the original staged config.
    /// No factory rewrites the checkpoint configuration during loading.
    static func factorySelection(for configuration: [String: Any], modelID: String? = nil) -> FactorySelection {
        if configuration["model_type"] as? String == "mimo_v2" { return .nativeMiMo }
        return ModelMediaPolicy.advertisesMedia(configuration, modelID: modelID) ? .vision : .text
    }

    static func factorySelection(at directory: URL, modelID: String?) -> FactorySelection {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
            let configuration = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .text }
        return factorySelection(for: configuration, modelID: modelID)
    }

    /// Load the checkpoint at `directory`, VLM-aware.
    static func loadContainer(
        from directory: URL, modelID: String? = nil, verifiedArtifacts: VerifiedModelArtifacts? = nil,
        requireVerifiedArtifacts: Bool = false
    ) async throws -> MLXLMCommon.ModelContainer {
        try FlashNextLoadRefusal.check(modelID)
        let data = try configurationBytes(
            at: directory, verifiedArtifacts: verifiedArtifacts, required: requireVerifiedArtifacts)
        let base = try JSONDecoder().decode(BaseConfiguration.self, from: data)
        try FlashNextLoadRefusal.checkLoad(modelID, type: base.modelType, directory: directory)
        guard !GLM5NextPromptPolicy.applies(modelType: base.modelType) else {
            throw GLM5NextManagedLoadError.managedLoadRequired
        }
        var tokenizerLoader = LocalTokenizerLoader(
            verifiedArtifacts: verifiedArtifacts, requireVerifiedArtifacts: requireVerifiedArtifacts)
        tokenizerLoader.preparesByteVocabulary = EarlyEnginePreparation.isEnabled()
        // No SDK factory builds this model; its pinned installer does. Its
        // tokenizer reads the same verified artifacts as every other load.
        if MuseGlimmerModelPolicy.isModelType(base.modelType) {
            guard MuseGlimmerModelPolicy.enabled else { throw CocoaError(.featureUnsupported) }
            return try await MuseGlimmerServingLoad.container(
                from: directory, modelID: modelID, tokenizerLoader: tokenizerLoader)
        }
        let configuration = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let selection = factorySelection(for: configuration, modelID: modelID)
        guard selection != .nativeMiMo else { throw MiMoV26ServingLoadError.managedLoadRequired }
        let adopted = try Qwen4ExpPLEResidency.adoptForLoadIfQwen4Exp(directory: directory)
        // Construction owns a temporary binding. A native Qwen4 model takes
        // its own lease, so unload/deinit does not depend on path bookkeeping.
        defer { if adopted { Qwen4ExpPLEResidency.release(directory: directory) } }
        var loaded: MLXLMCommon.ModelContainer?
        do {
            let container: MLXLMCommon.ModelContainer
            if selection == .vision {
                container = try await VLMModelFactory.shared.loadContainer(
                    from: directory, using: tokenizerLoader)
            } else {
                container = try await LLMModelFactory.shared.loadContainer(
                    from: directory, using: tokenizerLoader)
            }
            loaded = container
            try await container.perform { context in
                try (context.model as? any Qwen4ExpExternalPLEValidating)?.validateExternalPLEResources()
                if let reporting = context.model as? any Qwen4ExpPLEResidencyReporting {
                    Qwen4NgramResidency.reportLoaded(
                        reporting.pleResidency, modelType: base.modelType, modelID: modelID)
                }
            }
            return container
        } catch {
            await releaseExternalResources(in: loaded)
            throw error
        }
    }

    /// Call only after engine drain (or on a failed load before serving).
    /// Explicit closure drops mmap handles and bounded row buffers before
    /// survivor grants grow; model deinit remains the backstop.
    static func releaseExternalResources(in container: MLXLMCommon.ModelContainer?) async {
        guard let container else { return }
        await container.perform { context in
            (context.model as? any Qwen4ExpExternalPLEReleasing)?.releaseExternalPLEResources()
        }
    }
}
