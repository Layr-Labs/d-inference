// Copyright © 2026 Eigen Labs.
import Foundation

/// The Qwen4-35B-A3B speed settings of the M5 Max: the M5 Ultra's, measured
/// there, without the ones that do not pay on it or reach other models. They
/// always take the shared form, so an M5 Max refuses no model for them.
extension SDKFeatureDefaults {
    /// Exactly `0` leaves an M5 Max at the SDK's defaults.
    public static let m5MaxProfileKey = "DARKBLOOM_QWEN4_M5_MAX_PROFILE"

    /// Prompts keep the 4,096-token chunks and are read one at a time: smaller
    /// chunks change answers, and reading three side by side delays the first
    /// token of a request that would have started alone. The settings named
    /// here were measured on the M5 Ultra only.
    static let m5MaxLeftOutKeys: Set<String> = slotShippingKeys.union([
        "DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS",
        "DARKBLOOM_CBV2_FILTERED_DRAW",
        "DARKBLOOM_CBV2_TOPK_ROWS",
        "DARKBLOOM_QWEN4_CACHE_ATTENTION",
        "DARKBLOOM_QWEN4_COHORT_MIXER_ROWS",
        "DARKBLOOM_QWEN4_COHORT_ONE_WINDOW",
        "DARKBLOOM_QWEN4_COHORT_WINDOW_ROWS",
        "DARKBLOOM_QWEN4_DENSE_WINDOW_1K",
        "DARKBLOOM_QWEN4_FINAL_HC_ROWS",
        "DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED",
        "DARKBLOOM_QWEN4_HOST_INDEX_INTEGERS",
        "DARKBLOOM_QWEN4_IMAGE_PIPELINE",
        "DARKBLOOM_QWEN4_VISION_ROTATED_QKV",
        "DARKBLOOM_QWEN4_JOINT_INDEX",
        "DARKBLOOM_QWEN4_MIXED_LONG_ROWS",
        "DARKBLOOM_QWEN4_JOINT_KV",
        "DARKBLOOM_QWEN4_MTP_BY_DRAFTER",
        "DARKBLOOM_QWEN4_MTP_COHORT_DRAFT_LISTS",
        "DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT",
        "DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS",
        "DARKBLOOM_QWEN4_PLANE_HEAD_COHORT",
        "DARKBLOOM_QWEN4_QSA_POOLED_KEY_KERNEL",
        "DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN",
        "DARKBLOOM_QWEN4_SELECTED_KV_VIEWS",
        "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT",
        "DARKBLOOM_QWEN4_PROMPT_ROOM_MS",
        "DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY",
        "DARKBLOOM_QWEN4_MTP_COPY_STEP",
        "DARKBLOOM_QWEN4_MTP_COPY_STEP_ALONE",
        "DARKBLOOM_QWEN4_MTP_COPY_STEP_MATCH",
        "DARKBLOOM_QWEN4_MTP_DENSE_HISTORY",
        "DARKBLOOM_QWEN4_SHORT_ATTENTION_CODE",
        "DARKBLOOM_QWEN4_ATTENTION_PLACES",
        "DARKBLOOM_QWEN4_CACHE_ATTENTION_ALONE",
        "DARKBLOOM_QWEN4_SELECT_TILES",
        "DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE",
        "DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN",
        "DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS",
        "DARKBLOOM_QWEN4_WEIGHT_WARM_FOUR_ONLY",
        "DARKBLOOM_QWEN4_SPACING_IN_TEXT",
    ])

    static let m5MaxSettings: [String: String] = shippingSettings
        .filter { !m5MaxLeftOutKeys.contains($0.key) && shippingScope($0.key) != .aloneOnly }
        .mapValues(\.value)
}
