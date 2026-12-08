// Copyright © 2026 Eigen Labs.

import Foundation

/// The one home of Muse Glimmer 30B's identity. Every policy list that names
/// the model (scan label, paged KV, SSD prefix default, sampling, MTP, tool
/// choice) and every request-path rule keyed by its `model_type` reads it
/// here, never from its own string.
///
/// Exact-artifact lists use `matches(modelId:modelType:)`. Rules that follow
/// the model's wire protocol (template context, output channels, tool frames,
/// stop tokens) use `isModelType`: any artifact of the type speaks it.
///
/// This grants nothing by itself. Admission to the engine's supported set,
/// runtime capability, cache security and admission floors stay separate.
public enum MuseGlimmerModelPolicy {
    /// Working catalog identity. A placeholder until the owner names the
    /// listing; renaming it is a change to this line only.
    public static let catalogModelID = "muse-glimmer-30b"

    /// The pinned NVIDIA NVFP4 download as a local Hugging Face cache names it.
    public static let localModelID = "nvidia/Muse-Glimmer-30B-NVFP4"

    /// The Eigen Labs Hugging Face mirror carrying the adapted chat template.
    public static let eigenLabsModelID = "EigenLabs/Muse-Glimmer-30B-NVFP4"

    public static let allModelIDs: Set<String> = [
        catalogModelID,
        localModelID,
        eigenLabsModelID,
    ]

    public static let modelType = "muse_glimmer"

    /// The checkpoint's trained context (`max_position_embeddings`).
    public static let contextTokens = 131_072

    /// ModelOpt mixed precision led by NVFP4 weights; the scan reports it.
    public static let quantizationLabel = "nvfp4"

    /// The deepest draft a row may take. The depth policy also holds it to
    /// the engine's tested window.
    public static let maximumDraftTokens = 7

    /// The depth of each row when two decoding requests share a round:
    /// 2 × (3 + 1) target rows, the verify width of one row at the cap.
    public static let pairedRoundDraftTokens = 3

    /// The depth of each row when three or four decoding requests share a
    /// round (`DARKBLOOM_MTP_MUSE_GLIMMER_ROWS=wide`): at most
    /// 4 × (2 + 1) target rows.
    public static let wideRoundDraftTokens = 2

    /// The SDK numerics profile this provider serves the tower with: what
    /// `MuseGlimmerTextModel.numericsProfile` reports once exact windows are
    /// on. A load whose tower reports anything else fails, and the checkpoint
    /// fingerprint carries the tower's own report. An SDK pin that renames the
    /// profile changes this line only, after its live run.
    public static let servedNumericsProfile = "muse-glimmer-exact-windows-v4"

    public static func matchesModelID(_ id: String?) -> Bool {
        id.map(allModelIDs.contains) ?? false
    }

    public static func isModelType(_ modelType: String?) -> Bool {
        modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == Self.modelType
    }

    /// Muse Glimmer 30B runs in local-only mode (`--local` / Desktop Studio)
    /// and is never advertised to the Darkbloom coordinator pool or enrolled
    /// in Autopilot.
    public static func isLocalOnlyModel(modelID: String?, modelType: String? = nil) -> Bool {
        matchesModelID(modelID) || isModelType(modelType)
    }

    public static func matches(modelId: String?, modelType: String?) -> Bool {
        matchesModelID(modelId) && isModelType(modelType)
    }

    /// The context a slot advertises: the trained window, never more than the
    /// loaded model's own bound. Nil for any other model.
    public static func contextLimit(
        modelId: String?, modelType: String?, nativeContextTokens: Int
    ) -> Int? {
        guard matches(modelId: modelId, modelType: modelType), nativeContextTokens > 0 else { return nil }
        return min(contextTokens, nativeContextTokens)
    }
}
