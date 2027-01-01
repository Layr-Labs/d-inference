// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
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
        "DARKBLOOM_COORDINATOR_TOOL_NULL_COMPAT",
        "DARKBLOOM_TOOL_ORDER_RESTORE", "DARKBLOOM_TRUTHFUL_AUX_BUDGET", "DARKBLOOM_EXCEEDS_NODE_REASON",
        "DARKBLOOM_QWEN4_TRUTHFUL_LISTING",
        "DARKBLOOM_LOGPROB_RAW_BYTES", "DARKBLOOM_LOGPROB_BYTE_FALLBACK", "DARKBLOOM_TOOL_SCHEMA_TRISTATE", "DARKBLOOM_FLINT_SURROGATE_PAIRS",
        "DARKBLOOM_CONTENDED_PREFILL_ADMISSION", "DARKBLOOM_PROVIDER_SCALAR_MARKERS",
        "DARKBLOOM_SEED_ANY_INTEGER", "DARKBLOOM_MAX_COMPLETION_TOKENS", "DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR",
        "DARKBLOOM_FINAL_MEDIA_REFUSALS",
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
        // The local API's TTFT trace (diagnostic).
        "DARKBLOOM_TTFT_TRACE",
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

        // CBv2 multi-decode hold cap; any non-negative integer is an opt-in.
        "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP",
        // Qwen4 6-row head tile one-chunk geometry; `1`/`true`/`yes`/`on` is an opt-in.
        "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6",
        // CBv2 prefill/decode policy (6 default-OFF switches).
        "DARKBLOOM_CBV2_DECODE_PRIORITY",
        "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS",
        "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET",
        "DARKBLOOM_CBV2_DECODE_FIXED_COST",
        "DARKBLOOM_CBV2_DECODE_ROW_COST",
        "DARKBLOOM_CBV2_PREFILL_TOKEN_COST",
        // Q14 layer-sliced prefill switches (default OFF).
        "DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS",
        "DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS",
        // Qwen4 MTP depth policy; an on word is an opt-in.
        "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY",
        // QSA output gate fused into the pipelined PV values kernel; on words
        // only, after the load-time bit-exact self-check.
        "DARKBLOOM_QWEN4_QSA_GATE_FUSED",
        // Qwen4 rows-adjacent MoE front band; `1`/`true`/`yes`/`on` is an opt-in.
        "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND",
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


    /// The Qwen4 cohort verify-row budget is an opt-in integer: every non-empty
    /// value reaches the installed service, and a near name does not.
    @Test func theMTPCohortRowBudgetSwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "8", "16", "1000000", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET_MAX", "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET2",
            "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET_MIN", "darkbloom_qwen4_mtp_cohort_row_budget",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "8") == nil, "\(unlisted)")
        }
    }

    /// The QSA gate fusion is an opt-in word switch: every non-empty value
    /// reaches the installed service, and a near name does not.
    @Test func theQsaGateFusionSwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_QSA_GATE_FUSED"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "true", "yes", "on", "force", "off", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_QSA_GATE_FUSE", "DARKBLOOM_QWEN4_QSA_GATE_FUSED2",
            "DARKBLOOM_QWEN4_QSA_GATE_FUSED_MAX", "DARKBLOOM_QWEN4_QSA_GATE_FUSED_ON",
            "darkbloom_qwen4_qsa_gate_fused",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    /// The Qwen4 rows-adjacent MoE front band is an opt-in on-word or band:
    /// every non-empty value reaches the installed service, and a near name does not.
    @Test func theQwen4MultirowMoEFrontBandSwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "true", "on", "4", "32", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT", "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND_MAX",
            "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND2", "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BANDS",
            "darkbloom_qwen4_multirow_moe_front_band",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "4") == nil, "\(unlisted)")
        }
    }

    /// The batched sparse decode/verify optimization switch is a strict
    /// default-OFF opt-in: every non-empty value reaches the installed
    /// service, an empty value is dropped, and a near name is not listed.
    @Test func theBatchedSparseOptSwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["1", "all", "pipe", "wide,parts", "gather", "verify", "off", "0"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        #expect(Self.forwarded(key, "") == nil)
        for unlisted in [
            "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT=1", "DARKBLOOM_QWEN4_SPARSE_BATCH_OPTS",
            "DARKBLOOM_QWEN4_SPARSE_BATCH_OPT2", "darkbloom_qwen4_sparse_batch_opt",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    /// The Qwen4 MTP depth policy is an opt-in on word: every non-empty value
    /// reaches the installed service, and a near name does not.
    @Test func theMTPDepthPolicySwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "on", "true", "yes", "off", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY2", "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY_MAX",
            "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY_MIN", "DARKBLOOM_QWEN4_MTP_DEPTH",
            "darkbloom_qwen4_mtp_depth_policy",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    /// The multi-decode hold cap is an opt-in integer: every non-empty value
    /// reaches the installed service, and a near name does not.
    @Test func theMultiDecodeHoldCapSwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "16", "1000000", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_CBV2_MULTI_DECODE_HOLD", "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP2",
            "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP_MIN", "darkbloom_cbv2_multi_decode_hold_cap",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "16") == nil, "\(unlisted)")
        }
    }

    /// The Qwen4 6-row head tile geometry is an opt-in on-word: every
    /// non-empty value reaches the installed service, and a near name does not.
    @Test func theQwen4HeadTileRows6SwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "true", "on", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_HEAD_TILE", "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6_MIN",
            "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6_OFF", "DARKBLOOM_QWEN4_HEAD_TILE_ROW6",
            "darkbloom_qwen4_head_tile_rows6",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    /// The W7F QSA headpack/overlay switches are forwarded at
    /// any non-empty value; near names are not.
    @Test func theQwen4QSAHeadpackAndOverlaySwitchesAreForwardedAndNearNamesAreNot() {
        for key in [
            "DARKBLOOM_QWEN4_QSA_DIAG_SKIP_SELECTOR",
            "DARKBLOOM_QWEN4_QSA_DIAG_SKIP_SCORE",
            "DARKBLOOM_QWEN4_QSA_DIAG_SKIP_TOPK",
            "DARKBLOOM_QWEN4_QSA_DIAG_SKIP_ATTEND",
            "DARKBLOOM_QWEN4_QSA_DIAG_GATHER_PIN",
            "DARKBLOOM_QWEN4_QSA_DIAG_TOPK_PARTS",
            "DARKBLOOM_QWEN4_QSA_DIAG_TOPK_SINGLE",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(key))
            #expect(Self.forwarded(key, "1") == nil)
        }
        // W16-02: QSA_HEADPACK_SCORE and QSA_POOLED_OVERLAY are production-gated
        // arms forwarded at their exact reviewed values only (Qwen4ProductionArmsTests).
        let keys = [
            "DARKBLOOM_QWEN4_QSA_POOLED_INPLACE",
            "DARKBLOOM_QWEN4_QSA_SELECT_REFRESH",
        ]
        for key in keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["0", "1", "32", "64", "bogus"] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(key + "_MAX"), "\(key)")
            #expect(Self.forwarded(key + "2", "1") == nil, "\(key)")
            #expect(Self.forwarded(key.lowercased(), "1") == nil, "\(key)")
        }
    }

    /// The W15-08 plain long-context stack opt-ins are forwarded at any
    /// non-empty value; near names are not. `DARKBLOOM_QWEN4_QSA_SELECTOR_V2`
    /// is a reviewed kill switch (`0` is its restoring value).
    @Test func theQwen4PlainLongCtxStackSwitchesAreForwardedAndNearNamesAreNot() {
        let keys = [
            "DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK", "DARKBLOOM_QWEN4_QSA_WIDE_BN",
            "DARKBLOOM_QWEN4_QSA_TOPK_PARTITIONS",
        ]
        for key in keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["0", "1", "8", "32", "bogus"] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(key + "_MAX"), "\(key)")
            #expect(Self.forwarded(key + "2", "1") == nil, "\(key)")
            #expect(Self.forwarded(key.lowercased(), "1") == nil, "\(key)")
        }
        let selectorV2 = "DARKBLOOM_QWEN4_QSA_SELECTOR_V2"
        #expect(Qwen4KillSwitches.byKey[selectorV2]?.restore == .offWord)
        #expect(Self.forwarded(selectorV2, "0") == "0")
        #expect(Self.forwarded(selectorV2, "1") == nil)
        #expect(Self.forwarded(selectorV2 + "_MAX", "0") == nil)
    }

    /// The W11A plain B=1 single-command-buffer opt-in is forwarded at any
    /// non-empty value; near names are not.
    @Test func theQwen4PlainSingleCBSwitchIsForwardedAndANearNameIsNot() {
        let key = "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["0", "1", "true", "yes", "on", "off", "bogus"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB_MAX", "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB2",
            "DARKBLOOM_QWEN4_PLAIN_SINGLE", "darkbloom_qwen4_plain_single_cb",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    /// Empty child values are dropped from the installed environment, and the
    /// managed `SPARSE_SELECT_WIDE` key also drops unreviewed values (only
    /// restore values forward). Whitespace-only values are forwarded for
    /// `PLAIN_SINGLE_CB` (LaunchAgent drops only ""); the SDK canonical rule
    /// treats empty or whitespace-only values as unset for both keys, matching
    /// the installed view and keeping foreground/installed parity under the
    /// stack.
    @Test func theStackChildSwitchEmptyAndUnreviewedValuesMatchInstalledOmission() {
        let stack = "DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK"
        let single = "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB"
        let wide = Qwen4ExpProductionArms.sparseSelectWideKey
        for raw in ["", "true", "on", "bogus", " 2 "] {
            let installed = LaunchAgent.passthroughEnvironment(
                from: [stack: "1", single: raw, wide: raw], injected: [],
                qwen4ResidencyProjected: false)
            let expectedSingle: String? = raw.isEmpty ? nil : raw
            #expect(installed[stack] == "1", "\(raw)")
            #expect(installed[single] == expectedSingle, "\(raw)")
            #expect(installed[wide] == nil, "\(raw)")
        }
        for raw in ["", " \t ", "true", "bogus"] {
            let installed = LaunchAgent.passthroughEnvironment(
                from: [stack: "1", wide: raw], injected: [],
                qwen4ResidencyProjected: false)
            #expect(installed == [stack: "1"], "\(raw)")
        }
        for raw in [" ", "\t\n"] {
            let installed = LaunchAgent.passthroughEnvironment(
                from: [stack: "1", single: raw], injected: [],
                qwen4ResidencyProjected: false)
            #expect(installed[single] == raw, "\(raw)")
            #expect(installed[stack] == "1", "\(raw)")
        }
        for off in ["0", "off", " OFF "] {
            let installed = LaunchAgent.passthroughEnvironment(
                from: [stack: "1", wide: off], injected: [],
                qwen4ResidencyProjected: false)
            #expect(installed[wide] == off, "\(off)")
        }
        for on in ["1", " 1 "] {
            let installed = LaunchAgent.passthroughEnvironment(
                from: [stack: "1", wide: on], injected: [],
                qwen4ResidencyProjected: false)
            #expect(installed[wide] == nil, "\(on)")
        }
    }

    /// CBv2 prefill/decode policy switches forward their exact names and
    /// values (off words, integer ranges, and malformed strings the SDK
    /// rejects) to both foreground and installed-service environments; near
    /// names are not forwarded.
    @Test func thePrefillDecodePolicySwitchesAreForwardedExactly() throws {
        let keys = [
            "DARKBLOOM_CBV2_DECODE_PRIORITY",
            "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS",
            "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET",
            "DARKBLOOM_CBV2_DECODE_FIXED_COST",
            "DARKBLOOM_CBV2_DECODE_ROW_COST",
            "DARKBLOOM_CBV2_PREFILL_TOKEN_COST",
            "DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS",
            "DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS",
        ]
        var environment: [String: String] = [:]
        for (index, key) in keys.enumerated() {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            let value = index == 0 ? "off" : "\(index * 7)"
            environment[key] = value
            let foreground = LaunchAgent.passthroughEnvironment(
                from: environment, injected: [], qwen4ResidencyProjected: false)
            #expect(foreground[key] == value, "\(key)")
        }
        let installed = LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)
        #expect(installed == environment)
        for unlisted in [
            "DARKBLOOM_CBV2_DECODE_PRIORITY_ON", "DARKBLOOM_CBV2_DECODE_PRIORITY2",
            "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS_MAX",
            "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET2",
            "DARKBLOOM_CBV2_DECODE_FIXED_COST_MIN",
            "DARKBLOOM_CBV2_DECODE_ROW_COST_MAX",
            "DARKBLOOM_CBV2_PREFILL_TOKEN_COST2",
            "DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS_MAX",
            "DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS2",
            "darkbloom_cbv2_decode_priority",
            "darkbloom_qwen4_prefill_slice_layers",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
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

    /// W15-04 wide-window REG_FAST prompt MoE opt-in is strict default-OFF and reaches the installed service at any non-empty value.
    @Test func qwen4PrefillRegFastWideIsForwardedAtAnyValue() {
        let key = "DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE"
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for value in ["1", "on", "off", "0"] {
            #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
        }
        #expect(Self.forwarded(key, "") == nil)
        for unlisted in ["DARKBLOOM_QWEN4_PFMOE_REG_FAST_WIDE2", "DARKBLOOM_QWEN4_PFMOE_REG_FAST"] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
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

    /// Two to four requests decoding together read their recurrent states in
    /// place. An installed service can bring the copies back, and an operator
    /// value that leaves the new path on is not written to its plist.
    @Test func statesInPlaceIsForwardedOffOnly() {
        let key = "DARKBLOOM_QWEN4_GDN_STATES_IN_PLACE"
        let entry = Qwen4KillSwitches.byKey[key]
        #expect(entry?.restoringValue == "0")
        #expect(entry?.changesCapacity == false)
        #expect(entry?.onByDefault == true)
        for value in ["0", "false", "no", " OFF "] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for value in ["", "1", "on", "invalid"] {
            #expect(Self.forwarded(key, value) == nil, "\(value)")
        }
    }

    /// The M5 Ultra's profile lets a request that follows a grammar draft in
    /// larger groups (`DARKBLOOM_QWEN4_MTP_GRAMMAR_GROUPS`, whose `0` brings the
    /// rule back). This older key wins over it: `1` brings the rule back in an
    /// installed service too, and every word that lifted it still lifts it.
    @Test func grammarAloneIsForwardedBothWays() {
        let key = "DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE"
        let entry = Qwen4KillSwitches.byKey[key]
        #expect(entry?.restoringValue == "1")
        #expect(entry?.changesCapacity == false)
        #expect(entry?.onByDefault == false)
        for value in ["1", "0", "false", "no", "off"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for value in ["", "2", "invalid"] {
            #expect(Self.forwarded(key, value) == nil, "\(value)")
        }
    }

    /// Requests with images draft on an M5 Ultra. An installed service can go
    /// back to answering them without drafts, or to drafting only for one alone.
    @Test func imageRequestDraftsAreForwardedAtRestoringValuesOnly() {
        for key in ["DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS", "DARKBLOOM_QWEN4_MULTIROW_POSITIONS"] {
            let entry = Qwen4KillSwitches.byKey[key]
            #expect(entry?.restoringValue == "0")
            #expect(entry?.changesCapacity == false)
            #expect(entry?.onByDefault == false)
            for value in ["0", "false", "no", " OFF "] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            for value in ["", "1", "on", "invalid"] {
                #expect(Self.forwarded(key, value) == nil, "\(key)=\(value)")
            }
        }
        let alone = "DARKBLOOM_QWEN4_MTP_IMAGE_ALONE"
        #expect(Qwen4KillSwitches.byKey[alone]?.restoringValue == "1")
        #expect(Qwen4KillSwitches.byKey[alone]?.changesCapacity == false)
        for value in ["1", "true", "yes", " ON "] {
            #expect(Self.forwarded(alone, value) == value, "\(value)")
        }
        for value in ["", "0", "off", "invalid"] {
            #expect(Self.forwarded(alone, value) == nil, "\(value)")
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


    /// Prefill opt-ins are off by default and reach the installed
    /// service at any non-empty value (including the parser's race/force words).
    @Test func eachQwen4PrefillOptInIsForwardedExactly() {
        let keys = [
            "DARKBLOOM_QWEN4_GDN_HALF_OUT_V2",
            "DARKBLOOM_QWEN4_GDN_HALF_OUT_JOIN",
            "DARKBLOOM_QWEN4_GDN_PREFILL_FGATES",
            "DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE_V2",
            "DARKBLOOM_QWEN4_PREFILL_DENSE_TALL",
            "DARKBLOOM_QWEN4_PREFILL_DENSE_V2",
            "DARKBLOOM_QWEN4_PREFILL_DENSE_GDN_IN_TILES",
            "DARKBLOOM_QWEN4_QSA_FUSED_GATED",
            "DARKBLOOM_QWEN4_MOE_COMBINE_VEC8",
            "DARKBLOOM_QWEN4_PFMOE_PANELS",
            "DARKBLOOM_QWEN4_PFMOE_AHEAD",
        ]
        for key in keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["1", "race", "force", "pair2", "128x32", "256x32", "off", "0"] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            #expect(Self.forwarded(key, "") == nil, "\(key) empty")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_PREFILL_DENSE", "DARKBLOOM_QWEN4_GDN_HALF_OUT",
            "DARKBLOOM_QWEN4_QSA_FUSED_GATED2", "DARKBLOOM_QWEN4_PFMOE_PANELS_MIN",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    @Test func eachQwen4KillOf20261207IsForwardedAtItsRestoringValueOnly() {
        #expect(Self.qwen4KillsOf20261207.count == 89)
        // W16-02 production arms forward their exact reviewed on token and
        // restoring `0` through `Qwen4ProductionArmsTests`.
        for (key, value) in Self.qwen4KillsOf20261207
        where !Qwen4ExpProductionArms.managedKeys.contains(key) {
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
