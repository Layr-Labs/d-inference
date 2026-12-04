// Copyright © 2026 Eigen Labs.
import Foundation

/// Exact identities for the qualified native Qwen4 artifacts. Feed slugs and HF
/// locators other than these are not runtime aliases; architecture/artifact
/// checks still apply.
public enum Qwen4ModelIdentity {
    /// One qualified native Qwen4 build. Builds share the native engine,
    /// paging, complete prefix checkpoints and embedded MTP; their media
    /// geometry, templates and n-gram residency defaults differ.
    public enum Build: Sendable, Hashable, CaseIterable {
        /// Qwen 3.8 Flash-Next (`qwen4_exp`).
        case flashNext
        /// Qwen4-35B-A3B (`qwen4_moe`).
        case qwen4MoE35BA3B

        /// The exact top-level `config.json` `model_type` of the build's full
        /// (vision-bearing) checkpoint.
        public var modelType: String {
            switch self {
            case .flashNext: "qwen4_exp"
            case .qwen4MoE35BA3B: "qwen4_moe"
            }
        }

        /// The native context the build declares, for listings that have no
        /// loaded configuration yet. Loaded native configuration wins.
        public var nativeContextTokens: Int {
            switch self {
            case .flashNext: 262_144
            case .qwen4MoE35BA3B: 1_048_576
            }
        }
    }

    public static let registryModelID = "qwen3.8-flash-next"
    public static let legacyModelID = "DarkBloom/Qwen3.8-Flash-Next-Q4-mtp"

    /// Qwen4-35B-A3B's registry ID; its served artifact (the oQ4e weights
    /// plus Qwen's `tokenizer-compat` tokenizer and template); and, as an
    /// alias, the upstream oQ4e repository those weights come from.
    public static let qwen4MoERegistryModelID = "qwen4-35b-a3b"
    public static let qwen4MoEArtifactModelID = "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"
    public static let qwen4MoEUpstreamModelID = "mlx-community/Qwen4-35B-A3B-oQ4e-mtp"

    /// The qualified build an exact model ID names; nil for any other ID.
    /// Matching is exact and case-sensitive.
    public static func build(for modelID: String?) -> Build? {
        switch modelID {
        case registryModelID, legacyModelID: .flashNext
        case qwen4MoERegistryModelID, qwen4MoEArtifactModelID, qwen4MoEUpstreamModelID: .qwen4MoE35BA3B
        default: nil
        }
    }

    public static func isQualified(_ modelID: String?) -> Bool {
        build(for: modelID) != nil
    }

    /// A qualified ID together with its own build's exact full-checkpoint
    /// `model_type`, as written in `config.json`. Native media, tool framing
    /// and inner-reasoning policies require both.
    public static func isQualified(_ modelID: String?, nativeModelType modelType: String?) -> Bool {
        guard let build = build(for: modelID) else { return false }
        return modelType == build.modelType
    }
}
