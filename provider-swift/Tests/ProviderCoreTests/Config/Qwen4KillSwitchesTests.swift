// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// The reviewed native Qwen4 kill switches reach an installed service, only at
/// a value that restores the earlier path, and a kernel switch no longer costs
/// a reviewed serving profile.
@Suite("Qwen4 kill switches in the service")
struct Qwen4KillSwitchesTests {
    static let capacity: Set<String> = [
        "DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB",
        "DARKBLOOM_QWEN4_BATCHED_QSA", "DARKBLOOM_QWEN4_MULTIROW", "DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL",
        "DARKBLOOM_QWEN4_MTP_COHORTS", "DARKBLOOM_QWEN4_MTP_ROW_WIDTHS", "DARKBLOOM_QWEN4_MTP_CHAINED_BASELINE",
        "DARKBLOOM_CBV2_MTP_CHAINED_PROBE", "DARKBLOOM_QWEN4_WIDE_PREFILL",
        // Added on 2026-12-07: the cohort cap, and what admission charges a row.
        "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS", "DARKBLOOM_QWEN4_MTP_STATE_SPECS",
        "DARKBLOOM_QWEN4_MTP_DECLARE_NATIVE", "DARKBLOOM_QWEN4_MTP_BACKLOG_MIRROR_COUPLED",
        "DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE", "DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED", "DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION",
        "DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT",
    ]
    /// Switches whose new behaviour removed something: `1` brings it back.
    static let restoreWithOne: Set<String> = [
        "DARKBLOOM_QWEN4_MTP_D3_BUMP", "DARKBLOOM_QWEN4_MTP_COPY_ROUNDS_AS_SAMPLES",
        "DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK", "DARKBLOOM_QWEN4_MTP_IMAGE_ALONE",
    ]
    /// Switches the SDK compares to one exact value: an inverted-polarity
    /// `1` and a width.
    static let restoreWithExactValue: [String: String] = [
        "DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB": "64",
        "DARKBLOOM_QWEN4_A3B_PREFILL_TILES": "1", "DARKBLOOM_QWEN4_HC_SPLIT": "16",
    ]
    /// Switches with multiple exact restoring values: `4` restores
    /// 0.10.25's c4-off cap, `5` pins the SDK default, and `2` restores 0.10.26's solo-only cap.
    static let restoreWithOneOf: [String: [String]] = [
        "DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE": ["1", "0", "false", "no", "off"],
        "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS": ["0", "2"],
        "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS": ["4", "5", "2"],
    ]
    /// Added on 2026-12-07 and not on by default for every target: on for
    /// Qwen4-35B-A3B only (an on word reaches every Qwen4 target), the
    /// per-model defaults, the cohort cap and today's opt-ins.
    static let addedNotOnForEveryTarget: Set<String> = [
        "DARKBLOOM_QWEN4_CHECKPOINT_GRID", "DARKBLOOM_QWEN4_CHECKPOINT_DUAL_TIER",
        "DARKBLOOM_QWEN4_MTP_RESTORE_HOST", "DARKBLOOM_QWEN4_MTP_SHORT_PRIME",
        "DARKBLOOM_QWEN4_MTP_TAIL_V2", "DARKBLOOM_QWEN4_MTP_TRIM_BACKLOG",
        "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB", "DARKBLOOM_CBV2_AUX_VM_PAGES",
        "DARKBLOOM_CBV2_LEAF_FIRST", "DARKBLOOM_CBV2_MANIFEST_BOUNDS", "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX",
        "DARKBLOOM_QWEN4_QSA_SELECTOR_V2", "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH",
        "DARKBLOOM_QWEN4_QSA_SCORE_BALANCE", "DARKBLOOM_QWEN4_QSA_GATHER_V2",
        "DARKBLOOM_QWEN4_MIRROR_BOUNDED", "DARKBLOOM_QWEN4_INDEX_CAPACITY_V2",
        "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS", "DARKBLOOM_QWEN4_GDN_VEC_STATE",
        "DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL", "DARKBLOOM_QWEN4_MTP_EARLY_DRAFTS", "DARKBLOOM_QWEN4_HC_RPT8",
        "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE", "DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH", "DARKBLOOM_QWEN4_CPU_PRERAMP",
        "DARKBLOOM_QWEN4_SAMPLER_FUSED", "DARKBLOOM_QWEN4_TOPK_FIRST_DRAW", "DARKBLOOM_QWEN4_PREFILL_MIRROR_RELEASE",
        "DARKBLOOM_QWEN4_HC_FOLD", "DARKBLOOM_QWEN4_QMV_NARROW_TILE", "DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH",
        "DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH", "DARKBLOOM_QWEN4_DENSE_DECODE_READ",
        "DARKBLOOM_QWEN4_DENSE_ROWS_READ", "DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE",
        "DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT", "DARKBLOOM_QWEN4_IDLE_WAKE",
        "DARKBLOOM_QWEN4_IDLE_WAKE_LONG_BACKOFF", "DARKBLOOM_QWEN4_IDLE_WAKE_COALESCE",
        "DARKBLOOM_QWEN4_QSA_SCORE_TILE", "DARKBLOOM_QWEN4_PREFILL_GATHER_SCRATCH",
        "DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS", "DARKBLOOM_QWEN4_PREFILL_STATE_TIE",
        "DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE", "DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED", "DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION",
        "DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT",
    ]
    /// On for an M5 Ultra only, where drafts for requests with images and the
    /// wide prompt launches were measured. A serving provider drops every value but the restoring one.
    static let onForM5UltraOnly: Set<String> = [
        "DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS", "DARKBLOOM_QWEN4_MULTIROW_POSITIONS",
        "DARKBLOOM_QWEN4_HC_PREFILL_DOWN_WIDE", "DARKBLOOM_QWEN4_SHARED_GATE_UP_WIDE", "DARKBLOOM_QWEN4_GDN_WIDE_GATED_NORM",
    ]
    static let perModelMTPDefaults: Set<String> = [
        "DARKBLOOM_QWEN4_MTP_CONTEXT_COPY", "DARKBLOOM_QWEN4_MTP_COST_REFRESH", "DARKBLOOM_QWEN4_MTP_PRIME_TOKENS",
        "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB", "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_ALL", "DARKBLOOM_QWEN4_MTP_PREFOLD",
    ]
    /// Qwen4-35B-A3B's stop-string MTP rows (`SDKFeatureDefaults.qwen4StopStringMTPKey`):
    /// on by default for A3B's model types only (`qwen4_moe`, `qwen4_moe_text`; unset
    /// and `1` alike) and reaching no other model; `0` restores target-only stop-string
    /// rows; never a capacity switch.
    static let onForA3BRestoreWithZero: Set<String> = ["DARKBLOOM_QWEN4_MTP_STOP_STRINGS"]
    /// Diagnostics (token-logging round logs, profilers, stage repeats, dumps),
    /// non-exact or experimental opt-ins, tuning knobs and test-only keys.
    static let neverForwarded = [
        "DARKBLOOM_QWEN4_MTP_ROUND_LOG", "DARKBLOOM_QWEN4_MTP_DRAFT_PROFILE", "DARKBLOOM_QWEN4_DECODE_PROFILE",
        "DARKBLOOM_QWEN4_PREFILL_PROFILE", "DARKBLOOM_QWEN4_STAGE_REPEAT", "DARKBLOOM_QWEN4_DUMP_DIR",
        "DARKBLOOM_QWEN4_DECODE_PROFILE_MAX_ROWS", "DARKBLOOM_QWEN4_QMV_MULTI_TOKEN",
        "DARKBLOOM_QWEN4_LAYER_ASYNC_EVERY", "DARKBLOOM_QWEN4_GDN_VALUE_BLOCK", "DARKBLOOM_QWEN4_QSA_DECODE_GATHER",
        "DARKBLOOM_QWEN4_QMV_ANY_N", "DARKBLOOM_QWEN4_QMV_FORCE_FAST",
        // Opt-ins, tuning and diagnostics the SDK added on 2026-12-04.
        "DARKBLOOM_QWEN4_GDN_DEFER_Y", "DARKBLOOM_QWEN4_HC_WARM", "DARKBLOOM_QWEN4_HC_TOKEN_MINOR",
        "DARKBLOOM_QWEN4_MOE_FRONT_PAIRED", "DARKBLOOM_QWEN4_MULTIROW_MOE_EXPERT_ORDER",
        "DARKBLOOM_QWEN4_MTP_DRAFT_HEAD_BITS", "DARKBLOOM_QWEN4_GDN_STEP_ROWS",
        "DARKBLOOM_QWEN4_STAGE_DIAG", "DARKBLOOM_CBV2_MTP_COST_TRACE",
        // Tuning numbers, lab arms and diagnostics on the SDK's page of 2026-12-07.
        "DARKBLOOM_QWEN_MTP_MAX_DRAFT", "DARKBLOOM_QWEN4_MTP_SKIP_COLD_PROMPT_REPLAY", "DARKBLOOM_QWEN4_QSA_STRIDED_KV", "DARKBLOOM_QWEN4_QSA_INDEXER_STEEL",
        "DARKBLOOM_QWEN4_QSA_STEEL_BK128", "DARKBLOOM_QWEN4_QSA_LAYER_SYNC", "DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT_K",
        "DARKBLOOM_QWEN4_QSA_QUERY_TILE", "DARKBLOOM_QWEN4_AFFINE_Q8_BM", "DARKBLOOM_QWEN4_PLE_ROW_BUFFER_MB",
        "DARKBLOOM_QWEN4_EXACT_ROUTER", "DARKBLOOM_QWEN4_NAX_DEVICE_TESTS", "DARKBLOOM_QWEN4_QMV_LOG_SHAPES",
        "DARKBLOOM_QWEN4_DECODE_COARSE_PROFILE", "DARKBLOOM_QWEN4_QSA_DECODE_OUTPUT_PARTITIONS",
    ]

    @Test func theListIsReviewed() {
        let keys = Qwen4KillSwitches.all.map(\.key)
        #expect(keys.count == 225)
        #expect(Set(keys).count == keys.count)
        #expect(Set(Qwen4KillSwitches.all.filter(\.changesCapacity).map(\.key)) == Self.capacity)
        #expect(Set(Qwen4KillSwitches.all.filter { !$0.onByDefault }.map(\.key))
            == Self.perModelMTPDefaults.union(Self.restoreWithOne).union(Self.restoreWithExactValue.keys)
                .union(Self.restoreWithOneOf.keys)
                .union(["DARKBLOOM_QWEN4_BATCHED_QSA", "DARKBLOOM_QWEN4_PREFILL_MIRROR",
                        "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"])
                .union(Self.addedNotOnForEveryTarget).union(Self.onForM5UltraOnly))
        #expect(Set(Qwen4KillSwitches.all.filter { $0.restore == .onWord }.map(\.key)) == Self.restoreWithOne)
        for (key, value) in Self.restoreWithExactValue {
            #expect(Qwen4KillSwitches.byKey[key]?.restore == .exactly(value), "\(key)")
        }
        #expect(Set(Qwen4KillSwitches.all.compactMap {
            if case .oneOf = $0.restore { $0.key } else { nil }
        }) == Set(Self.restoreWithOneOf.keys))
        for (key, values) in Self.restoreWithOneOf {
            #expect(Qwen4KillSwitches.byKey[key]?.restore == .oneOf(values), "\(key)")
        }
        for key in Self.onForA3BRestoreWithZero {
            let entry = Qwen4KillSwitches.byKey[key]
            #expect(entry?.restore == .offWord, "\(key)")
            #expect(entry?.onByDefault == true, "\(key)")
            #expect(entry?.changesCapacity == false, "\(key)")
        }
        for key in keys {
            #expect(key.hasPrefix("DARKBLOOM_QWEN4_") || key.hasPrefix("DARKBLOOM_CBV2_")
                || ["DARKBLOOM_RESPONSES_TEXT_FORMAT", "DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK"].contains(key), "\(key)")
        }
        for key in Self.neverForwarded { #expect(!keys.contains(key), "\(key)") }
    }

    @Test func storageOverridesAreExact() {
        for key in ["DARKBLOOM_CBV2_AUX_VM_PAGES", "DARKBLOOM_CBV2_LEAF_FIRST",
                    "DARKBLOOM_CBV2_MANIFEST_BOUNDS", "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX"] {
            for value in ["0", "1", "on", " 1", "false", "2"] {
                let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value])[key]
                #expect(forwarded == (["0", "1"].contains(value) ? value : nil))
            }
        }
        let key = "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB"
        for value in ["0", "1", "256", "512", "513", "-1", " 1", "01"] {
            let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value])[key]
            #expect(forwarded == (["0", "1", "256", "512"].contains(value) ? value : nil))
        }
    }

    @Test func restoringValuesAreForwardedAndNothingElse() {
        for entry in Qwen4KillSwitches.all {
            let key = entry.key
            let restoring = entry.restoringValue
            let opposite = restoring == "1" ? "0" : "1"
            for candidate in entry.restoringValues {
                #expect(LaunchAgent.passthroughEnvironment(from: [key: candidate], qwen4ResidencyProjected: false)[key]
                    == candidate, "\(key)=\(candidate)")
            }
            for other in [opposite, "", "2", "4096"] where !entry.restoringValues.contains(other) {
                if key == "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB", ["1", "2"].contains(other) { continue }
                if ["DARKBLOOM_CBV2_AUX_VM_PAGES", "DARKBLOOM_CBV2_LEAF_FIRST", "DARKBLOOM_CBV2_MANIFEST_BOUNDS",
                    "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX"].contains(key), other == "1" { continue }
                #expect(LaunchAgent.passthroughEnvironment(from: [key: other], qwen4ResidencyProjected: false)[key]
                    == nil, "\(key)=\(other)")
            }
            for word in ["off", " OFF ", "false", "no"] {
                let forwarded = LaunchAgent.passthroughEnvironment(
                    from: [key: word], qwen4ResidencyProjected: false)[key]
                let restores = entry.restore == .offWord || entry.restoringValues.contains(word)
                #expect(forwarded == (restores ? word : nil), "\(key)=\(word)")
            }
            for word in ["on", " TRUE ", "yes"] {
                let forwarded = LaunchAgent.passthroughEnvironment(
                    from: [key: word], qwen4ResidencyProjected: false)[key]
                #expect(forwarded == (entry.restore == .onWord ? word : nil), "\(key)=\(word)")
            }
        }
        // Exactly `0` for the switches the SDK compares raw.
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_GDN_FUSED_GATES"]?.restore == .zero)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_MULTIROW_LAYER_ASYNC"]?.restore == .zero)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB"]?.restore == .offWord)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_HC_WIDE_SPLIT"]?.restore == .zero)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_EXACT_SHARED_GATE"]?.restore == .zero)
        // Prefill NAX and pipelined GDN kill switches: on by default for prefill,
        // forwarded at off words so operators can roll back to Steel/Kahan in production.
        for key in ["DARKBLOOM_QWEN4_QSA_NAX", "DARKBLOOM_QWEN4_QSA_INDEXER_NAX", "DARKBLOOM_QWEN4_GDN_PIPELINED"] {
            #expect(Qwen4KillSwitches.byKey[key]?.restore == .offWord, "\(key)")
            #expect(Qwen4KillSwitches.byKey[key]?.onByDefault == true, "\(key)")
            #expect(Qwen4KillSwitches.byKey[key]?.changesCapacity == false, "\(key)")
        }
        // An exact value: neither its words nor the other width.
        for (key, value) in ["DARKBLOOM_QWEN4_A3B_PREFILL_TILES": "true", "DARKBLOOM_QWEN4_HC_SPLIT": "32"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [key: value], qwen4ResidencyProjected: false)[key]
                == nil, "\(key)=\(value)")
        }
        // Cohort cap forwards exact `4` (0.10.25 c4-off), `5` (SDK default), and `2` (0.10.26 solo-only), and rejects every other value.
        let cohortKey = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"
        for allowed in ["4", "5", "2"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [cohortKey: allowed], qwen4ResidencyProjected: false)[cohortKey]
                == allowed, "\(cohortKey)=\(allowed)")
        }
        for rejected in ["", "0", "1", "3", "6", " 2 ", " 4 ", " 5 ", "04", "off", "on", "invalid"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [cohortKey: rejected], qwen4ResidencyProjected: false)[cohortKey]
                == nil, "\(cohortKey)=\(rejected)")
        }
        for key in Self.neverForwarded {
            for value in ["0", "1", "off"] {
                #expect(LaunchAgent.passthroughEnvironment(from: [key: value], qwen4ResidencyProjected: false)[key]
                    == nil, "\(key)=\(value)")
            }
        }
        // Several at once, beside the keys the allowlist already carries.
        let environment = ["DARKBLOOM_QWEN4_MULTIROW": "0", "DARKBLOOM_QWEN4_HC_FUSED": "off",
            "DARKBLOOM_QWEN4_MTP_ROUND_LOG": "1", "DARKBLOOM_QWEN4_NATIVE_ENCODER": "0"]
        let forwarded = LaunchAgent.passthroughEnvironment(from: environment, qwen4ResidencyProjected: false)
        #expect(forwarded["DARKBLOOM_QWEN4_MULTIROW"] == "0")
        #expect(forwarded["DARKBLOOM_QWEN4_HC_FUSED"] == "off")
        #expect(forwarded["DARKBLOOM_QWEN4_MTP_ROUND_LOG"] == nil)
        #expect(forwarded["DARKBLOOM_QWEN4_NATIVE_ENCODER"] == "0")
    }

    @Test func kernelSwitchesKeepReviewedProfilesAndCapacitySwitchesDropThem() {
        for entry in Qwen4KillSwitches.all where entry.key.hasPrefix("DARKBLOOM_QWEN4_")
            || entry.key.hasPrefix("DARKBLOOM_CBV2_") {
            for restoring in entry.restoringValues {
                let restored = ServingPerformanceProfiles.runtimeOverridesAreAbsent([entry.key: restoring])
                #expect(restored == !entry.changesCapacity, "\(entry.key)=\(restoring)")
            }
            let opposite = entry.restoringValue == "1" ? "0" : "1"
            let other = ServingPerformanceProfiles.runtimeOverridesAreAbsent([entry.key: opposite])
            let reviewed = entry.onByDefault || entry.restoringValues.contains(opposite)
            #expect(other == (!entry.changesCapacity && reviewed), "\(entry.key)=\(opposite)")
        }
        // A key outside both prefixes never touched the profile.
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(["DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK": "1"]))
        // A value that is neither the restore nor the default, an unlisted key
        // and a diagnostic still drop the profile.
        for environment in [["DARKBLOOM_QWEN4_MTP_PRIME_TOKENS": "2048"], ["DARKBLOOM_QWEN4_HC_FUSED": "2"],
                            ["DARKBLOOM_QWEN4_FUTURE_TUNING": "0"], ["DARKBLOOM_QWEN4_QMV_MULTI_TOKEN": "1"],
                            ["DARKBLOOM_QWEN4_MTP_ROUND_LOG": "1"], ["DARKBLOOM_CBV2_FUTURE_TUNING": "0"]] {
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(environment), "\(environment)")
        }
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_QWEN4_GDN_FUSED_STEP": "0", "DARKBLOOM_QWEN4_HC_FUSED": "off", "DARKBLOOM_PREFIX_CACHE": "0"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_QWEN4_GDN_FUSED_STEP": "0", "DARKBLOOM_QWEN4_MULTIROW": "0"]))
    }
}
