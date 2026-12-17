// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// Every kill switch can be thrown on an installed Mac: the LaunchAgent writes
/// it into the service plist. Provider-read and SDK-read switches ride
/// `LaunchAgent.inferencePassthroughEnvKeys` at any value; the native Qwen4
/// kills ride `Qwen4KillSwitches`, at their restoring value only. Pinned here:
/// the switches that landed on 2026-12-04.
@Suite("Kill switches reach the installed service")
struct KillSwitchForwardingTests {
    /// On by default; `0`, `false`, `no` or `off` restores the earlier path.
    static let allowlisted = [
        // Provider.
        "DARKBLOOM_TOOL_ORDER_RESTORE", "DARKBLOOM_TRUTHFUL_AUX_BUDGET", "DARKBLOOM_EXCEEDS_NODE_REASON",
        "DARKBLOOM_QWEN4_TRUTHFUL_LISTING",
        "DARKBLOOM_LOGPROB_RAW_BYTES", "DARKBLOOM_LOGPROB_BYTE_FALLBACK", "DARKBLOOM_TOOL_SCHEMA_TRISTATE", "DARKBLOOM_FLINT_SURROGATE_PAIRS",
        "DARKBLOOM_CONTENDED_PREFILL_ADMISSION", "DARKBLOOM_PROVIDER_SCALAR_MARKERS",
        "DARKBLOOM_SEED_ANY_INTEGER", "DARKBLOOM_MAX_COMPLETION_TOKENS", "DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR",
        "DARKBLOOM_REASONING_TOKENS_FROM_IDS", "DARKBLOOM_SUPER_STOP_SCOPE",
        "DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE", "DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE",
        // On for Qwen4-35B-A3B only; `0` holds no model's calls.
        "DARKBLOOM_TOOL_ARGUMENT_GRAMMAR", "DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP",
        "DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK", "DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR",
        "DARKBLOOM_QWEN4_JSON_ANSWERS",
        // A Qwen4-35B-A3B logprobs request without a thinking control renders no thinking.
        "DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF",
        // The contended fallback's floor; `0` restores 0.10.24's admission.
        "DARKBLOOM_TTFT_RATE_FLOOR",
        // Two decode-only steps between prompt chunks for Qwen4-35B-A3B; `0` holds none.
        "DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS",
        // The Qwen4 wired residency's idle heartbeat; `0` holds none.
        "DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS",
        // SDK.
        "DARKBLOOM_STREAM_FAILURE_CLASS", "DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED",
        "DARKBLOOM_RESPONSES_INCOMPLETE_ITEM", "DARKBLOOM_TOOL_ARGUMENT_ORDER", "DARKBLOOM_TOOL_PARSER_FIXES",
        "DARKBLOOM_QWEN_VALUE_CLOSE",
    ]

    /// The SDK's Qwen4 kills of 2026-12-04, at their restoring values: the
    /// three docs/qwen4-kill-switches.md lists that were missing, then those
    /// the SDK read before its page listed them.
    static let qwen4Kills: [String: String] = [
        "DARKBLOOM_QWEN4_A3B_PREFILL_TILES": "1", "DARKBLOOM_QWEN4_GDN_PREFILL_FOLD": "0",
        "DARKBLOOM_QWEN4_QSA_ONE_WARP": "0",
        "DARKBLOOM_QWEN4_EXACT_SHARED_GATE": "0", "DARKBLOOM_QWEN4_HC_SPLIT": "16",
        "DARKBLOOM_QWEN4_MULTIROW_ROUTER_GEMV": "0", "DARKBLOOM_QWEN4_MULTIROW_MOE_ROUTER_LAUNCH": "0",
        "DARKBLOOM_QWEN4_MULTIROW_MOE_ROWS_ADJACENT": "0", "DARKBLOOM_QWEN4_MULTIROW_QMV_MULTI_TOKEN": "0",
        "DARKBLOOM_QWEN4_HEAD_MULTIROW": "0", "DARKBLOOM_QWEN4_GDN_ROW_STATES": "0",
        "DARKBLOOM_CBV2_PAGED_ROWS_SDPA": "0", "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_CAP": "0",
        "DARKBLOOM_CBV2_MTP_COLD_REFRESH": "0", "DARKBLOOM_QWEN4_MTP_PREFOLD": "0",
        "DARKBLOOM_QWEN4_QMV_MULTI_GROUPED": "0", "DARKBLOOM_QWEN4_QMV_SPLIT_WINDOW": "0",
        "DARKBLOOM_QWEN4_MOE_TAIL_LANE_COMBINE": "0", "DARKBLOOM_QWEN4_MOE_FRONT_EARLY_RANKS": "0",
        "DARKBLOOM_QWEN4_MOE_PREFILL": "0", "DARKBLOOM_QWEN4_QSA_KEY_MAJOR": "0",
        "DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL_PREFILL": "0", "DARKBLOOM_QWEN4_PREFILL_MIRROR_GROW": "0",
    ]

    /// The SDK's behaviour switches of 2026-12-07 (integration 2ea7c1f7's
    /// kill-switch page) the reviewed list lacked, at their restoring values.
    static let qwen4KillsOf20261207: [String: String] = [
        "DARKBLOOM_QWEN4_MULTIROW_QMV_SPLIT_WINDOW": "0", "DARKBLOOM_QWEN4_QSA_PAGED_SELECTED": "0",
        "DARKBLOOM_QWEN4_PAGED_SELECTED_GATHER_BOUND": "0", "DARKBLOOM_QWEN4_QSA_PARALLEL_SCORES": "0",
        "DARKBLOOM_QWEN4_QSA_PARALLEL_FULL_KV": "0", "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS": "4",
        "DARKBLOOM_QWEN4_AFFINE_QMM": "0", "DARKBLOOM_QWEN4_AFFINE_INJECT_PAD": "0",
        "DARKBLOOM_QWEN4_AFFINE_QMV": "0", "DARKBLOOM_QWEN4_GATHER_QMM": "0", "DARKBLOOM_QWEN4_BF16_HIDDEN": "0",
        "DARKBLOOM_QWEN4_FUSE_ELEMENTWISE": "0", "DARKBLOOM_QWEN4_GDN_BLOCKED": "0",
        "DARKBLOOM_QWEN4_GDN_STACKED_VERIFY": "0", "DARKBLOOM_QWEN4_HC_COMPILE": "0",
        "DARKBLOOM_QWEN4_HC_HYBRID": "0", "DARKBLOOM_QWEN4_NATIVE_QSA": "0", "DARKBLOOM_QWEN4_QSA_INDEXER": "0",
        "DARKBLOOM_QWEN4_QSA_TOPK": "0", "DARKBLOOM_QWEN4_QSA_STEEL": "0", "DARKBLOOM_QWEN4_QSA_INDEX_CAPACITY": "0",
        "DARKBLOOM_QWEN4_QSA_VERIFY_GATHER": "0", "DARKBLOOM_QWEN4_PLE_DEFERRED": "0",
        "DARKBLOOM_QWEN4_PLE_GATHER": "0", "DARKBLOOM_QWEN4_WEIGHTED_UNSORT": "0", "DARKBLOOM_QWEN4_EXACT_HEAD": "0",
        "DARKBLOOM_QWEN4_LAYER_ASYNC": "0", "DARKBLOOM_QWEN4_GDN_VEC_STATE": "0",
        "DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL": "0", "DARKBLOOM_QWEN4_MTP_EARLY_DRAFTS": "0",
        "DARKBLOOM_QWEN4_HC_RPT8": "0", "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE": "0",
        "DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH": "0", "DARKBLOOM_QWEN4_CPU_PRERAMP": "0",
        "DARKBLOOM_QWEN4_QSA_DECODE_SELECTOR": "0", "DARKBLOOM_QWEN4_QSA_FUSED_GATHER": "0",
        "DARKBLOOM_QWEN4_QSA_DECODE_CORE": "0", "DARKBLOOM_QWEN4_QSA_DECODE_QK": "0",
        "DARKBLOOM_QWEN4_QMV_TILE": "0", "DARKBLOOM_QWEN4_HEAD_TILE": "0", "DARKBLOOM_QWEN4_QSA_TILE": "0",
        "DARKBLOOM_QWEN4_QSA_COMPACT_VERIFY": "0", "DARKBLOOM_QWEN4_MOE_WINDOW_ROWS_ADJACENT": "0",
        "DARKBLOOM_QWEN4_RMSNORM_SG": "0", "DARKBLOOM_QWEN4_PLE_ID_KERNEL": "0", "DARKBLOOM_QWEN4_GREEDY_PICK": "0",
        "DARKBLOOM_QWEN4_MTP_HISTORY_COMPACT": "0", "DARKBLOOM_QWEN4_MIXED_DENSE_ROWS": "0",
        "DARKBLOOM_QWEN4_HC_ACT_ONCE": "0", "DARKBLOOM_QWEN4_GATHER_CAPACITY": "0",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP": "0", "DARKBLOOM_QWEN4_MOE_NAX_GATEUP": "0",
        "DARKBLOOM_QWEN4_MOE_NAX_ROWMAP": "0", "DARKBLOOM_QWEN4_MOE_NAX_SWIGLU": "0",
        "DARKBLOOM_QWEN4_MOE_NAX_DOWN": "0", "DARKBLOOM_QWEN4_QSA_INDEXER_STAGED": "0",
        "DARKBLOOM_QWEN4_QSA_TOPK_COMPACT": "0", "DARKBLOOM_QWEN4_GDN_PREFILL_MODULE": "0",
        "DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT": "0", "DARKBLOOM_QWEN4_GDN_PREFILL_PREWORK": "0",
        "DARKBLOOM_QWEN4_MTP_GRAMMAR_PAIR": "0", "DARKBLOOM_QWEN4_MTP_STEP_COMPACT": "0",
        "DARKBLOOM_QWEN4_MTP_STEP_HISTORY_STORAGE": "0", "DARKBLOOM_QWEN4_SAMPLER_FUSED": "0",
        "DARKBLOOM_QWEN4_TOPK_FIRST_DRAW": "0", "DARKBLOOM_QWEN4_PREFILL_MIRROR_RELEASE": "0",
        "DARKBLOOM_QWEN4_HC_FOLD": "0", "DARKBLOOM_QWEN4_QMV_NARROW_TILE": "0",
        "DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH": "0", "DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH": "0",
        "DARKBLOOM_QWEN4_DENSE_DECODE_READ": "0", "DARKBLOOM_QWEN4_DENSE_ROWS_READ": "0",
        "DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE": "0", "DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT": "0",
        "DARKBLOOM_QWEN4_IDLE_WAKE": "0", "DARKBLOOM_QWEN4_IDLE_WAKE_LONG_BACKOFF": "0",
        "DARKBLOOM_QWEN4_IDLE_WAKE_COALESCE": "0", "DARKBLOOM_QWEN4_QSA_SCORE_TILE": "0",
        "DARKBLOOM_QWEN4_PREFILL_GATHER_SCRATCH": "0", "DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS": "0",
        "DARKBLOOM_QWEN4_PREFILL_STATE_TIE": "0", "DARKBLOOM_QWEN4_MTP_STATE_SPECS": "0",
        "DARKBLOOM_QWEN4_MTP_DECLARE_NATIVE": "0", "DARKBLOOM_QWEN4_MTP_BACKLOG_MIRROR_COUPLED": "0",
        "DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE": "0", "DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT": "0",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED": "0", "DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION": "0",
        "DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT": "0",
    ]

    static func forwarded(_ key: String, _ value: String) -> String? {
        LaunchAgent.passthroughEnvironment(from: [key: value], injected: [], qwen4ResidencyProjected: false)[key]
    }

    /// Off by default; `1` turns the new path on.
    static let optIns = [
        "DARKBLOOM_TOOL_ARGUMENT_FORMATS", "DARKBLOOM_TOOL_PATTERN_REGEX",
        // Standing wired residency for Qwen4-35B-A3B.
        "DARKBLOOM_QWEN4_WIRED_RESIDENCY",
        // Model load/unload/hot-swap planner and transactional selection opt-in.
        "DARKBLOOM_MODEL_HOTSWAP_ARCH",
        // The local API's TTFT trace (diagnostic) and its held head's first-token wake.
        "DARKBLOOM_TTFT_TRACE", "DARKBLOOM_LOCAL_HEAD_HOLD_WAKE",
        // Only me's lifecycle loop writes its state files on change.
        "DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE",
        // Track 4 provider prefix-cache switches (default off; `1` opts in).
        "DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE",
        "DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS",
        "DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET",
        "DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION",
        "DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS",
        "DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR",
        "DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC",
        // Gemma 4's native encoder fast renderer is opt-in.
        "DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER",
        // Track 4 MLX SDK prefix-cache switches forwarded verbatim.
        "DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS",
        "DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT",
        "DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX",
        "DARKBLOOM_PREFIX_RECURRENT_PROMPT_END",
        // Provider wire fast path (byte-exact).
        "DARKBLOOM_PROVIDER_WIRE_FAST_PATH",
        // Provider coordinator-link tuning.
        "DARKBLOOM_PROVIDER_NET_TUNING",
        // Qwen4 paged KV bounded-quantum tail.
        "DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL",
    ]

    @Test func eachOptInIsForwardedOn() {
        for key in Self.optIns {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            let forwarded = Self.forwarded(key, "1")
            #expect(forwarded == "1", "\(key)")
        }
    }

    @Test func modelHotSwapSwitchForwardsNonEmptyValuesAndDefaultsOn() {
        let key = ModelHotSwapSwitch.environmentKey
        #expect(key == "DARKBLOOM_MODEL_HOTSWAP_ARCH")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        for value in ["1", "true", "on", "0", "off", "unexpected", " 0 "] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        #expect(Self.forwarded(key, "") == nil)
        #expect(ModelHotSwapSwitch.isEnabled(environment: [:]))
        #expect(ModelHotSwapSwitch.isEnabled(environment: [key: ""]))
        #expect(!ModelHotSwapSwitch.isEnabled(environment: [key: "0"]))
    }

    @Test func providerPrefixCacheSwitchesForwardExactValues() {
        for key in [
            "DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE",
            "DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS",
            "DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET",
            "DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION",
            "DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS",
            "DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR",
            "DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC",
        ] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["0", "false", "off", "on", "unexpected", " 0 "] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
        }
    }

    @Test func mlxPrefixCacheSwitchesForwardExactValues() {
        for key in [
            "DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS", "DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT",
            "DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX", "DARKBLOOM_PREFIX_RECURRENT_PROMPT_END",
        ] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["1", "true", "on", "0"] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
        }
    }

    /// The rate floor adds exactly one name, matched exactly: the switch is forwarded at
    /// any value, and a near name (a prefix or an extension of it) is not.
    @Test func theRateFloorSwitchIsForwardedAndANearNameIsNot() {
        #expect(DeadlineRateFloor.environmentKey == "DARKBLOOM_TTFT_RATE_FLOOR")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(DeadlineRateFloor.environmentKey))
        for value in ["0", "off", "1"] {
            #expect(Self.forwarded(DeadlineRateFloor.environmentKey, value) == value, "\(value)")
        }
        for unlisted in ["DARKBLOOM_TTFT_RATE", "DARKBLOOM_TTFT_RATE_FLOOR_FRACTION",
                         "DARKBLOOM_TTFT_RATE_FLOOR2", "darkbloom_ttft_rate_floor"] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "0") == nil, "\(unlisted)")
        }
    }

    @Test func eachAllowlistedSwitchIsForwardedOff() {
        #expect(Set(Self.allowlisted).count == Self.allowlisted.count)
        for key in Self.allowlisted {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["0", "off"] {
                let forwarded = Self.forwarded(key, value)
                #expect(forwarded == value, "\(key)=\(value)")
            }
        }
    }

    @Test func eachQwen4KillIsForwardedAtItsRestoringValueOnly() {
        #expect(Self.qwen4Kills.count == 23)
        for (key, value) in Self.qwen4Kills {
            let entry = Qwen4KillSwitches.byKey[key]
            #expect(entry?.restoringValue == value, "\(key)")
            #expect(entry?.changesCapacity == false, "\(key)")
            let forwarded = Self.forwarded(key, value)
            #expect(forwarded == value, "\(key)=\(value)")
            let other = value == "1" ? "0" : "1"
            let notForwarded = Self.forwarded(key, other)
            #expect(notForwarded == nil, "\(key)=\(other)")
        }
    }

    @Test func sparseSelectionAndCacheRollbacksNeverPersistOptIns() {
        for suffix in ["QSA_DECODE_SELECTOR", "QSA_SELECTOR_V2", "SPARSE_ROWS_BATCH",
                       "QSA_SCORE_BALANCE", "QSA_GATHER_V2", "MIRROR_BOUNDED", "INDEX_CAPACITY_V2",
                       "SPARSE_ROWS_SELECT_BATCH", "SPARSE_VERIFY_BATCH", "QSA_SCORE_TILE", "QSA_TOPK_COMPACT"] {
            let key = "DARKBLOOM_QWEN4_\(suffix)"
            for value in ["0", "false", "no", " OFF "] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            for value in ["1", "true", "yes", "on", "invalid"] {
                #expect(Self.forwarded(key, value) == nil, "\(key)=\(value)")
            }
        }
    }

    @Test func pagedSegmentsOnlyForwardTheSmallSegmentRollback() {
        let key = "DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB"
        #expect(Self.forwarded(key, "64") == "64")
        for value in ["", "0", "off", "064", " 64 ", "128", "512"] {
            #expect(Self.forwarded(key, value) == nil)
        }
    }

    @Test func mixedPrefillForwardsOnlyQualifiedStrides() {
        let key = "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"
        #expect(Self.forwarded(key, "0") == "0")
        #expect(Self.forwarded(key, "2") == "2")
        for value in ["", "off", " 0 ", "00", "-1", "02", "+2", " 2 ", "invalid"] + (1...40).filter({ $0 != 2 }).map(String.init) {
            #expect(Self.forwarded(key, value) == nil, "\(key)=\(value)")
        }
    }

    @Test func eachQwen4KillOf20261207IsForwardedAtItsRestoringValueOnly() {
        #expect(Self.qwen4KillsOf20261207.count == 89)
        for (key, value) in Self.qwen4KillsOf20261207 {
            let entry = Qwen4KillSwitches.byKey[key]
            #expect(entry?.restoringValue == value, "\(key)")
            #expect(entry?.changesCapacity == Qwen4KillSwitchesTests.capacity.contains(key), "\(key)")
            for restoring in entry?.restoringValues ?? [value] {
                #expect(Self.forwarded(key, restoring) == restoring, "\(key)=\(restoring)")
            }
            let other = value == "1" ? "0" : "1"
            #expect(Self.forwarded(key, other) == nil, "\(key)=\(other)")
        }
        let cohortKey = "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS"
        #expect(Qwen4KillSwitches.byKey[cohortKey]?.restoringValues == ["4", "5", "2"])
        for rejected in ["", "0", "1", "3", "6", " 2 ", " 4 ", " 5 ", "off", "invalid"] {
            #expect(Self.forwarded(cohortKey, rejected) == nil, "\(cohortKey)=\(rejected)")
        }
        let prepareKey = "DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS"
        #expect(Self.forwarded(prepareKey, "0") == "0")
        #expect(Self.forwarded(prepareKey, "off") == "off")
        #expect(Self.forwarded(prepareKey, "1") == nil)
    }
}
