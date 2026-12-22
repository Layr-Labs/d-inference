// Copyright © 2026 Eigen Labs.
import Foundation

/// Candidate Qwen4-35B-A3B settings for the M5 Max, which has no measured
/// profile. Off unless the operator turns them on (`m5MaxProfileKey`).
extension SDKFeatureDefaults {
    /// Exactly `1` applies `m5MaxCandidateSettings` on an M5 Max; unset, `0`
    /// and anything else apply none.
    public static let m5MaxProfileKey = "DARKBLOOM_QWEN4_M5_MAX_PROFILE"

    /// The M5 Ultra settings that can help on half the cores and bandwidth and
    /// raise no peak memory, at the Ultra's values. Three prompts at once,
    /// larger steps, the memory settings and the process-wide ones are left out.
    static let m5MaxCandidateKeys: Set<String> = [
        // Fewer draft tokens where verifying them costs more than they save.
        "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY", "DARKBLOOM_QWEN4_MTP_FIXED_DEPTH",
        // Verify kernels for two and three positions, chosen by timing on the Mac.
        "DARKBLOOM_QWEN4_GDN_W23_VEC", "DARKBLOOM_QWEN4_VERIFY_TILE8_W23_OUT", "DARKBLOOM_QWEN4_HC_FOLD_OPT",
        // Draft list and head with fewer GPU launches.
        "DARKBLOOM_QWEN4_DRAFT_LIST_FUSED", "DARKBLOOM_QWEN4_DRAFT_RESCORE_PANEL",
        "DARKBLOOM_QWEN4_MTP_FUSE_EMBED_NORMS", "DARKBLOOM_QWEN4_MTP_FUSE_FC_LOWGPR",
        "DARKBLOOM_QWEN4_MTP_FUSE_FINAL_HC_RESIDUAL",
        // Prompt experts and long-context selection.
        "DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE", "DARKBLOOM_QWEN4_PFMOE_REGFAST_VEC", "DARKBLOOM_QWEN4_PFMOE_WIDE_EARLY",
        "DARKBLOOM_QWEN4_QSA_WIDE_BN", "DARKBLOOM_QWEN4_QSA_QK_FAST", "DARKBLOOM_QWEN4_INDEX_QUERY_NARROW_SG1",
    ]

    static let m5MaxCandidateSettings: [String: String] =
        shippingSettings.filter { m5MaxCandidateKeys.contains($0.key) }.mapValues(\.value)
}
