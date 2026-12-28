// Copyright © 2026 Eigen Labs.
import Foundation

/// The one emergency off for every speed setting 0.11.3 makes and 0.11.2 did
/// not, beside the switch each has of its own. What 0.11.3 changed without a
/// setting stays as it is.
extension SDKFeatureDefaults {
    /// Exactly `0`, read at process start, gives every setting in
    /// `fasterIn0113` its way back; unset or `1` changes nothing. An operator's
    /// own value for one of them still wins.
    public static let faster0113Key = "DARKBLOOM_FASTER_0113"

    /// The settings this release makes and 0.11.2 did not. Speed only: a repair
    /// of answers is never listed here, so it stays on.
    static let fasterIn0113: Set<String> = inklingDrafterSpeed.union([
        "DARKBLOOM_CBV2_FILTERED_DRAW", "DARKBLOOM_CBV2_TOPK_ROWS",
        inklingAnyPromptLengthKey, inklingBannedTokenHeadKey, fastRestorePlanes, StartupWeightReading.earlyReadKey,
        StartupWeightReading.manyReadersKey,
        StartupReadOnce.environmentKey, RegistrationRead.environmentKey, StartupModelReads.environmentKey,
        StartupWeightReading.weightsInPlaceKey, KnownWeightFiles.environmentKey, FastTokenizerJSON.environmentKey,
        "DARKBLOOM_QWEN4_ATTENTION_PLACES", "DARKBLOOM_QWEN4_CACHE_ATTENTION", "DARKBLOOM_QWEN4_CACHE_ATTENTION_ALONE",
        "DARKBLOOM_QWEN4_COHORT_MIXER_ROWS", "DARKBLOOM_QWEN4_COHORT_ONE_WINDOW", "DARKBLOOM_QWEN4_COHORT_WINDOW_ROWS",
        "DARKBLOOM_QWEN4_DENSE_WINDOW_1K",
        "DARKBLOOM_QWEN4_FINAL_HC_ROWS", "DARKBLOOM_QWEN4_GDN_MULTIROW_DEFERRED", "DARKBLOOM_QWEN4_HOST_INDEX_INTEGERS",
        "DARKBLOOM_QWEN4_IMAGE_PIPELINE",
        "DARKBLOOM_QWEN4_JOINT_INDEX", "DARKBLOOM_QWEN4_JOINT_KV", "DARKBLOOM_QWEN4_MIXED_LONG_ROWS",
        "DARKBLOOM_QWEN4_MTP_BY_DRAFTER",
        "DARKBLOOM_QWEN4_MTP_COHORT_DRAFT_LISTS", "DARKBLOOM_QWEN4_MTP_COHORT_SECOND_DRAFT",
        "DARKBLOOM_QWEN4_MTP_COPY_STEP", "DARKBLOOM_QWEN4_MTP_COPY_STEP_ALONE", "DARKBLOOM_QWEN4_MTP_COPY_STEP_MATCH",
        "DARKBLOOM_QWEN4_MTP_DENSE_HISTORY", "DARKBLOOM_QWEN4_MTP_DRAFTS_SUBMITTED_ONCE",
        "DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS", "DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS",
        "DARKBLOOM_QWEN4_MTP_HISTORY_IN_TURN", "DARKBLOOM_QWEN4_PACKED_HEAD_GROUPS",
        "DARKBLOOM_QWEN4_PLANE_HEAD_COHORT", "DARKBLOOM_QWEN4_PREFILL_SHORT_RANGE_AHEAD", "DARKBLOOM_QWEN4_PROMPT_PAIR",
        "DARKBLOOM_QWEN4_PROMPT_PAIR_BESIDE", "DARKBLOOM_QWEN4_PROMPT_PAIR_IMAGES",
        "DARKBLOOM_QWEN4_PROMPT_ROOM_MS", "DARKBLOOM_QWEN4_QSA_POOLED_KEY_KERNEL", "DARKBLOOM_QWEN4_QSA_ROWS_WIDE_BN",
        "DARKBLOOM_QWEN4_SELECTED_KV_VIEWS", "DARKBLOOM_QWEN4_SELECT_TILES", "DARKBLOOM_QWEN4_SHORT_ATTENTION_CODE",
        "DARKBLOOM_QWEN4_SPACING_IN_TEXT",
        "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT", "DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY",
        "DARKBLOOM_QWEN4_VISION_ROTATED_QKV", "DARKBLOOM_QWEN4_WEIGHT_WARM_FOUR_ONLY",
    ])

    static func isBackTo0112(_ environment: [String: String]) -> Bool { environment[faster0113Key] == "0" }

    /// A profile's settings, with the way back for each new one while the emergency off is set.
    static func puttingBack(_ settings: [String: String], in environment: [String: String]) -> [String: String] {
        guard isBackTo0112(environment) else { return settings }
        return Dictionary(uniqueKeysWithValues: settings.map { key, value in
            (key, fasterIn0113.contains(key) ? shippingSettings[key]?.rollback ?? value : value)
        })
    }

    /// A chip's defaults, without the new ones while the emergency off is set.
    static func leavingOut(_ keys: [String], in environment: [String: String]) -> [String] {
        isBackTo0112(environment) ? keys.filter { !fasterIn0113.contains($0) } : keys
    }

    /// The startup line while the emergency off is set, naming what it turned
    /// off here; nil when it is not.
    static func backTo0112Line(environment: [String: String], profile: AppliedShippingProfile?, onByDefault: [String])
        -> String? {
        guard isBackTo0112(environment) else { return nil }
        let made = Set(onByDefault).union((profile?.settings ?? [:]).keys).union((profile?.slotSettings ?? [:]).keys)
        let off = made.intersection(fasterIn0113).sorted()
        return "\(faster0113Key)=0: \(off.count) speed settings of 0.11.3 are off"
            + (off.isEmpty ? " (this Mac's start makes none)" : " (\(off.joined(separator: ", ")))")
    }

    public static var backTo0112Line: String? {
        backTo0112Line(environment: ProcessInfo.processInfo.environment, profile: appliedProfile,
                       onByDefault: resolvedOnByDefault)
    }
}
