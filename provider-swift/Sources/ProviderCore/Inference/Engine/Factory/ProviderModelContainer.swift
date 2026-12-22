import Foundation
import MLXLMCommon
import MLXVLM
import ProviderCoreFoundation

/// Explicit serving ownership. Native diffusion is not represented by a dummy
/// autoregressive model; callers must choose the appropriate execution path.
enum ProviderModelContainer: Sendable {
    case autoregressive(ModelContainer)
    case nativeMiMo(ModelContainer, MiMoV26ServingLoad)
    case diffusion(DiffusionGemmaContainer)
    /// A model held by a cluster pair's two owner processes, never by this
    /// process: no container, weights or Metal state exist here. The handle
    /// is the slot's identity and carries the tokenizer and sizing the pair
    /// was published with (see `ProviderLoop+ClusterPairSlot`).
    case clusterPair(ClusterPairSlotHandle)
    /// The managed Super owner; it holds no `ModelContainer` and is never
    /// rebuilt from one (`ProviderLoop+NemotronSuper`).
    case nemotronSuper(NemotronSuperSlotOwner)

    var autoregressive: ModelContainer? {
        switch self {
        case .autoregressive(let value), .nativeMiMo(let value, _): value
        case .diffusion, .clusterPair, .nemotronSuper: nil
        }
    }
    var clusterPair: ClusterPairSlotHandle? {
        if case .clusterPair(let value) = self { value } else { nil }
    }
    var nemotronSuper: NemotronSuperSlotOwner? {
        if case .nemotronSuper(let owner) = self { owner } else { nil }
    }
    var diffusion: DiffusionGemmaContainer? {
        if case .diffusion(let value) = self { value } else { nil }
    }
    var identity: ObjectIdentifier {
        switch self {
        case .autoregressive(let value): ObjectIdentifier(value)
        case .nativeMiMo(let value, _): ObjectIdentifier(value)
        case .diffusion(let value): ObjectIdentifier(value)
        case .clusterPair(let value): ObjectIdentifier(value)
        case .nemotronSuper(let owner): ObjectIdentifier(owner)
        }
    }

    func tokenizerHandle(modelType: String?, directory: URL,
                         verifiedArtifacts: VerifiedModelArtifacts? = nil) async -> TokenizerHandle {
        switch self {
        case .autoregressive(let value):
            return await value.perform { context in
                TokenizerHandle.serving(context.tokenizer, modelType: modelType, modelDirectory: directory,
                                        verifiedArtifacts: verifiedArtifacts)
            }
        case .diffusion(let value):
            let artifactHashes = verifiedArtifacts?.fileDigests ?? [:]
            return await value.perform { TokenizerHandle($0.tokenizer, artifactHashes: artifactHashes) }
        case .nativeMiMo(let value, _):
            let artifactHashes = verifiedArtifacts?.fileDigests ?? [:]
            return await value.perform { TokenizerHandle($0.tokenizer, artifactHashes: artifactHashes) }
        case .clusterPair(let value):
            return value.tokenizer
        case .nemotronSuper(let owner):
            return owner.tokenizer
        }
    }

    func sizing(modelPath: URL?, defaultMaxTokens: Int) async -> SlotSizingSnapshot {
        switch self {
        case .autoregressive(let value):
            return await SlotSizingSnapshot.build(container: value, modelPath: modelPath,
                                                   fallbackDefaultMaxTokens: defaultMaxTokens)
        case .nativeMiMo(let value, let load):
            // Strict serial receipt covers the complete immutable parameter
            // closure. Embedded MTP/media are already included, not auxiliaries.
            let config = load.plan.bundlePlan.configuration
            let full = config.hybridLayerPattern.filter { $0 == 0 }.count
            let geometry = config.fullAttention
            let rate = full * (geometry.headDim + geometry.valueHeadDim) * geometry.keyValueHeads * 2
            return await value.perform { context in
                let actualBytes = context.model.parameters().flattened().reduce(0) { sum, item in
                    let next = sum.addingReportingOverflow(item.1.nbytes)
                    return next.overflow ? Int.max : next.partialValue
                }
                return SlotSizingSnapshot(weightsBytes: actualBytes,
                    fp16KVBytesPerToken: rate, maxContextLength: config.maxPositionEmbeddings,
                    defaultMaxTokens: min(config.maxPositionEmbeddings, defaultMaxTokens))
            }
        case .nemotronSuper(let owner):
            return owner.sizing
        case .diffusion(let value):
            return await value.perform { context in
                let config = context.model.configuration.textConfig
                let full = config.layerTypes.filter { $0 == "full_attention" }.count
                let rate = full * 2 * (config.globalKeyValueHeads ?? config.keyValueHeads)
                    * config.globalHeadDimension * 2
                return SlotSizingSnapshot(
                    weightsBytes: context.model.parameters().flattened().reduce(0) { $0 + $1.1.nbytes },
                    fp16KVBytesPerToken: rate, maxContextLength: config.maxPositionEmbeddings,
                    defaultMaxTokens: context.generationConfiguration.maxNewTokens)
            }
        case .clusterPair(let value):
            return value.sizing
        }
    }

    func releaseExternalResources() async {
        if let autoregressive { await ModelContainerLoading.releaseExternalResources(in: autoregressive) }
        // Native diffusion has no external mmap lease. Its engine must drain
        // before this container is dropped by the slot/newcomer owner.
    }
}
