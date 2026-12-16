import Foundation
import MLXLMCommon

extension PrefixCachePolicy {
    /// Uses part of the existing slot grant. Persistent assistants must opt
    /// into exact immutable prompt-history checkpoints before enabling reuse.
    /// `DARKBLOOM_CBV2_HYBRID_PREFIX_BYTES` sizes it; otherwise `defaultBytes`
    /// (a model policy's own size, where zero means no bank), else the lesser
    /// of 1 GiB and an eighth of the grant.
    static func hybridConfig(
        modelId: String, promptContractID: String?, kvBytesCapacity: Int,
        hasMTPDrafter: Bool, supportsMTPPrefixCheckpoint: Bool = false, defaultBytes: Int? = nil,
        environment: [String: String]
    ) -> CBv2HybridPrefixCacheConfig? {
        // Nemotron Super's resident bank replaces its durable SSD checkpoints
        // and carves up to 16 GiB from its KV grant, so keep explicit opt-in
        // semantics for Super while standard paged/hybrid slots default L1 ON.
        let isNemotronSuper = modelId == NemotronSuperServingPolicy.modelID
            || modelId == NemotronSuperLocalBinding.modelID
        let memoryEnabled = isNemotronSuper
            ? isExplicitMemoryEnabled(environment: environment)
            : isMemoryEnabled(environment: environment)
        guard memoryEnabled,
            !hasMTPDrafter || supportsMTPPrefixCheckpoint,
            let promptContractID, !promptContractID.isEmpty,
            environment["DARKBLOOM_CBV2_HYBRID_PREFIX_CACHE"] != "0"
        else { return nil }
        let requested = environment["DARKBLOOM_CBV2_HYBRID_PREFIX_BYTES"].flatMap(Int.init)
            ?? defaultBytes ?? min(1 << 30, max(0, kvBytesCapacity / 8))
        guard requested > 0, requested < kvBytesCapacity else { return nil }
        return CBv2HybridPrefixCacheConfig(
            maximumBytes: requested, modelID: modelId,
            promptContractID: promptContractID,
            buildID: "provider-\(ProviderCore.version)-recurrent-checkpoint-v1")
    }
}
