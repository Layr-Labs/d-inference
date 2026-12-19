// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderAppAttest
@testable import ProviderCore

/// The central LaunchAgent forwarding registry: every switch is classified
/// once, every reviewed value and off word reaches the installed plist exactly
/// as foreground mode sees it, and every forwarded switch is documented.
@Suite("LaunchAgent forwarding registry")
struct LaunchAgentForwardingRegistryTests {

    // Frozen snapshot from the parent allowlists at 2e301e74 plus the special
    // forwarding keys; do not regenerate from the registry under test.
    static let expectedInferenceKeys = [
        "DARKBLOOM_QWEN_FORCED_TOOL_THINKING", "DARKBLOOM_GPTOSS_COMMENTARY_CONTENT", "DARKBLOOM_QWEN_ABSORB_STRAY_THINK_CLOSE", "DARKBLOOM_TOOL_ORDER_RESTORE",
        "DARKBLOOM_TRUTHFUL_AUX_BUDGET", "DARKBLOOM_EXCEEDS_NODE_REASON", "DARKBLOOM_QWEN4_TRUTHFUL_LISTING", "DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS",
        "DARKBLOOM_CBV2_PREFILL_CHUNK", "DARKBLOOM_CBV2_STEP_TOKENS", "DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE", "DARKBLOOM_QWEN38_PREFILL_CHUNK",
        "DARKBLOOM_PREFILL_DEADLINE_MODE", "DARKBLOOM_TTFT_ADMISSION_FIXES", "DARKBLOOM_TTFT_REFUSAL_PROBE", "DARKBLOOM_CONTENDED_PREFILL_ADMISSION",
        "DARKBLOOM_TTFT_RATE_FLOOR", "DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE", "DARKBLOOM_TTFT_SHORT_PREFILL_FILTER", "DARKBLOOM_TTFT_IDLE_CACHE_SWEEP", "DARKBLOOM_TTFT_SEGMENT_RETENTION",
        "DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS", "DARKBLOOM_TTFT_MEDIA_PREP_STREAM", "DARKBLOOM_GEMMA_MEDIA_PREP_STREAM", "DARKBLOOM_MEMORY_AVAILABILITY",
        "DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY", "DARKBLOOM_GLM_PERSISTENT_WIRED_RESIDENCY", "DARKBLOOM_QWEN4_WIRED_RESIDENCY", "DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS",
        "DARKBLOOM_MIMO_COMPLETE_PREFIX", "DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS", "DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE", "DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION",
        "DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES", "DARKBLOOM_SSD_KV_TTL_MODE", "DARKBLOOM_LOCAL_CACHE_POLICY", "DARKBLOOM_TTFT_GDN_BLOCKED",
        "DARKBLOOM_MIMO_RECTANGULAR_VERIFY", "DARKBLOOM_GEMMA_JSON_ANSWERS", "DARKBLOOM_JSON_ANSWERS_MEDIA", "DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2",
        "DARKBLOOM_TTFT_PROMPT_CACHE", "DARKBLOOM_TTFT_PROMPT_CACHE_MB", "DARKBLOOM_TTFT_PROMPT_CACHE_VERIFY", "DARKBLOOM_TTFT_PROMPT_CACHE_TTL_SECONDS",
        "DARKBLOOM_UNAUTHORIZED_RECOVERY", "DARKBLOOM_STRICT_TOOL_GRAMMAR", "DARKBLOOM_STRICT_TOOL_GRAMMAR_ALL_TOOLS", "DARKBLOOM_QWEN36_STRICT_NULLABLE_CHOICE",
        "DARKBLOOM_NEMOTRON_TOOL_GRAMMAR", "DARKBLOOM_NEMOTRON_SUPER_TOOL_GRAMMAR", "DARKBLOOM_TTFT_TEMPLATE_LOOPS", "DARKBLOOM_INKLING_LATER_SYSTEM_AS_USER",
        "DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS", "DARKBLOOM_GEMMA_REOPENED_THOUGHTS", "DARKBLOOM_TTFT_COLD_LOAD_RELEASE", "DARKBLOOM_TTFT_SHAPE_WARMUP",
        "DARKBLOOM_CALIBRATION_FAST_RETRY", "DARKBLOOM_LENGTH_FINISH_AT_LIMIT", "DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS", "DARKBLOOM_STRICT_CALLS_AS_GENERATED",
        "DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS", "DARKBLOOM_LENGTH_FINISH_WITH_CALLS", "DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS", "DARKBLOOM_QWEN_CALL_END_GUARD",
        "DARKBLOOM_GLM_RECTANGULAR_VERIFY", "DARKBLOOM_GLM_JSON_ANSWERS", "DARKBLOOM_GLM_JSON_SCHEMA_MISS", "DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS",
        "DARKBLOOM_NEMOTRON_SUPER_DECODE_STEPS_BETWEEN_CHUNKS", "DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS", "DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS", "DARKBLOOM_TTFT_TRACE",
        "DARKBLOOM_LOCAL_HEAD_HOLD_WAKE", "DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE", "DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_IMAGES", "DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO",
        "DARKBLOOM_NEMOTRON_SUPER_FIRST_CONTENT_REFUSAL", "DARKBLOOM_MAX_IMAGES_PER_REQUEST", "DARKBLOOM_MEDIA_ON_EVERY_ROLE", "DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY",
        "DARKBLOOM_TTFT_STREAM_TOOL_CALLS", "DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS", "DARKBLOOM_TTFT_STREAM_FORCED_QWEN_TOOL_CALLS", "DARKBLOOM_TTFT_STREAM_FORCED_GPTOSS_TOOL_CALLS",
        "DARKBLOOM_INKLING_FORCED_TOOLS", "DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR", "DARKBLOOM_INKLING_REPEAT_CALL_GUARD", "DARKBLOOM_GPTOSS_TOOL_CALL_RECOVERY",
        "DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS", "DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS", "DARKBLOOM_JSON_ANSWER_GRAMMAR", "DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE",
        "DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED", "DARKBLOOM_QWEN_JSON_WHITESPACE_CAP", "DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES", "DARKBLOOM_QWEN_JSON_ANSWER_RESERVE",
        "DARKBLOOM_BONSAI9B_JSON_ANSWERS", "DARKBLOOM_QWEN4_JSON_ANSWERS", "DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE", "DARKBLOOM_TTFT_THINK_CONTENT_SEED",
        "DARKBLOOM_GEMMA4_NAX_ROW_MAP", "DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS", "DARKBLOOM_GEMMA4_CB_OPS", "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED", "DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE", "DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS", "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
        "DARKBLOOM_GEMMA4_IDLE_WAKE", "DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF", "DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE", "DARKBLOOM_CBV2_STEP_HOTPATH",
        "DARKBLOOM_CERTIFIED_TOKENS", "DARKBLOOM_GEMMA4_NAX_GROUP32", "DARKBLOOM_GEMMA4_FUSED_NORMS", "DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE",
        "DARKBLOOM_GEMMA4_FUSED_ROUTING", "DARKBLOOM_EXACT_GEGLU", "DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM", "DARKBLOOM_QWEN_MTP_MAX_BATCH",
        "DARKBLOOM_QWEN_MTP_ROW_WIDTHS", "DARKBLOOM_QWEN_MTP_COHORT_DRAFTS", "DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN", "DARKBLOOM_GEMMA_MTP_LONE_ROW",
        "DARKBLOOM_GEMMA_MTP_TWO_DRAFTS", "DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW", "DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS", "DARKBLOOM_GEMMA_LAYER_SUBMIT",
        "DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT", "DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS", "DARKBLOOM_MTP_PENALTY_ROWS", "DARKBLOOM_MTP_REPETITION_PENALTY_ROWS",
        "DARKBLOOM_MTP_STOP_STRING_ROWS", "DARKBLOOM_INKLING_MTP_MAX_DRAFT", "DARKBLOOM_INKLING_MTP_COUPLED", "DARKBLOOM_GEMMA4_MTP_COUPLED",
        "DARKBLOOM_QWEN36_MTP_STOP_STRINGS", "DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS", "DARKBLOOM_QWEN36_MTP_GRAMMAR", "DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT",
        "DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT", "DARKBLOOM_MTP_LOGPROB_ROWS", "DARKBLOOM_MTP_LOGIT_BIAS_ROWS", "DARKBLOOM_CBV2_MTP_BATCH_DEPTH",
        "DARKBLOOM_INKLING2_MTP_CB_OPS", "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE", "DARKBLOOM_CBV2_TOPK_FIRST", "DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD",
        "DARKBLOOM_QWEN4_PLE_RESIDENCY", "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE", "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID", "DARKBLOOM_CBV2_LAYER_SUBMIT",
        "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL", "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS", "DARKBLOOM_NATIVE_SEGMENT_RELEASE", "DARKBLOOM_NATIVE_REASONING_BUDGET",
        "DARKBLOOM_GEMMA_SCHEMA_COERCION", "DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING", "DARKBLOOM_GEMMA_QUOTED_LITERALS", "DARKBLOOM_GEMMA_FORMAT_RESAMPLE",
        "DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY", "DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT", "DARKBLOOM_GEMMA_GRAMMAR_TEXT", "DARKBLOOM_TOOL_ARGUMENT_ORDER",
        "DARKBLOOM_TOOL_PARSER_FIXES", "DARKBLOOM_QWEN_VALUE_CLOSE", "DARKBLOOM_FORCED_TOOL_WIDEN", "DARKBLOOM_TOOL_ARGUMENT_GRAMMAR",
        "DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP", "DARKBLOOM_QWEN_VALUE_CLOSE_FAST_MASK", "DARKBLOOM_QWEN_VALUE_CLOSE_GRAMMAR", "DARKBLOOM_STRICT_REQUEST_VALIDATION",
        "DARKBLOOM_DECLINED_REASONING_WITHHOLD", "DARKBLOOM_QWEN4_LOGPROBS_THINKING_OFF", "DARKBLOOM_PROVIDER_SCALAR_MARKERS", "DARKBLOOM_LOOP_GUARD",
        "DARKBLOOM_LOOP_EXIT_THINKING", "DARKBLOOM_GPTOSS_FINAL_EXIT", "DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY", "DARKBLOOM_GLM_TOOL_TEXT_FALLBACK",
        "DARKBLOOM_INKLING_UNDECLARED_CALL_TEXT", "DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL", "DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL", "DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL",
        "DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL", "DARKBLOOM_INKLING_THOUGHT_BUDGET", "DARKBLOOM_INKLING_MAX_TOKENS_CAP", "DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD",
        "DARKBLOOM_INKLING_AUTO_CALL_CHECK", "DARKBLOOM_INKLING_VALIDATE_EVERY_AUTO_CALL", "DARKBLOOM_INKLING_TOOL_REASONING_HOLD", "DARKBLOOM_GEMMA_TOOL_REASONING_HOLD",
        "DARKBLOOM_TOOL_REASONING_HOLD_QWEN4", "DARKBLOOM_INKLING_AUTO_CALL_RETRY", "DARKBLOOM_GEMMA_AUTO_CALL_RETRY", "DARKBLOOM_GEMMA_AUTO_CALL_CHECK",
        "DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS", "DARKBLOOM_GEMMA_AUTO_TOOL_FRAME_AT_LIMIT", "DARKBLOOM_TOOL_ARGUMENT_NULLS", "DARKBLOOM_TOOL_ARGUMENT_FORMATS",
        "DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL", "DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH", "DARKBLOOM_TOOL_SCHEMA_TRISTATE", "DARKBLOOM_TOOL_PATTERN_REGEX",
        "DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR", "DARKBLOOM_TOOL_CONSTRAINT_MASKS", "DARKBLOOM_FLINT_SURROGATE_PAIRS", "DARKBLOOM_LOGPROB_RAW_BYTES",
        "DARKBLOOM_LOGPROB_BYTE_FALLBACK", "DARKBLOOM_LOGPROB_FINITE_CLAMP", "DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER", "DARKBLOOM_SEED_ANY_INTEGER",
        "DARKBLOOM_MAX_COMPLETION_TOKENS", "DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR", "DARKBLOOM_REASONING_TOKENS_FROM_IDS", "DARKBLOOM_SUPER_STOP_SCOPE",
        "DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE", "DARKBLOOM_STREAM_FAILURE_CLASS", "DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED", "DARKBLOOM_RESPONSES_INCOMPLETE_ITEM",
        "DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING", "DARKBLOOM_GPTOSS_FORCED_TOOLS", "DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR", "DARKBLOOM_HARMONY_AUTO_TOOL_WIDEN",
        "DARKBLOOM_HARMONY_JSON_ANSWERS", "DARKBLOOM_GLM_MEDIA_GEOMETRY_RESERVATION", "DARKBLOOM_GLM_LONG_VIDEO_FIT", "DARKBLOOM_GLM_LONG_VIDEO_SAMPLING",
        "DARKBLOOM_QWEN_VIDEO_MAX_FRAMES", "DARKBLOOM_QWEN_VIDEO_MAX_TOKENS", "DARKBLOOM_QWEN4_VIDEO_BUDGET", "DARKBLOOM_QWEN4_NATIVE_ENCODER",
        "DARKBLOOM_GEMMA4_NATIVE_ENCODER", "DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY", "DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE", "DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION",
        "DARKBLOOM_QWEN4_IMAGE_TOKENS", "DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS", "DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS", "DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT",
        "DARKBLOOM_GLM_SHARED_GRANT_WAIT", "DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS", "DARKBLOOM_SUB_FLOOR_REFUSAL", "DARKBLOOM_COMPACT_FRAMING",
        "DARKBLOOM_PREFIX_CACHE_ADVERT_COALESCE", "DARKBLOOM_PREFIX_CACHE_MEDIA_PREFIX_KEYS", "DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET", "DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION",
        "DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS", "DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR", "DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS", "DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT",
        "DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX", "DARKBLOOM_PREFIX_RECURRENT_PROMPT_END", "DARKBLOOM_MIMO_FUSED_DECODE_NORMS", "DARKBLOOM_MIMO_DECODE_EXPERTS",
        "DARKBLOOM_MIMO_DECODE_ROUTER_GEMV", "DARKBLOOM_MIMO_RECTANGULAR_SCALAR_DENSE", "DARKBLOOM_MIMO_ROW_EXACT_PROJECTION",
        "DARKBLOOM_PROVIDER_WIRE_FAST_PATH", "DARKBLOOM_PROVIDER_NET_TUNING", "DARKBLOOM_WIRE_V2", "DARKBLOOM_MODEL_HOTSWAP_ARCH",
        "DARKBLOOM_CORESIDENCY_MM", "DARKBLOOM_MMAP_WEIGHTS", "DARKBLOOM_IDLE_RESIDENCY_HEARTBEAT", "DARKBLOOM_CBV2_IDLE_WAKE",
        "DARKBLOOM_CBV2_IDLE_WAKE_LONG_BACKOFF", "DARKBLOOM_CBV2_IDLE_WAKE_COALESCE", "DARKBLOOM_CBV2_WARM_FINISHING_CLAIM", "DARKBLOOM_CBV2_FINISHING_LANE_MAX_TOKENS",
        "DARKBLOOM_CBV2_PREFILL_COMPLETION_PUBLISH", "DARKBLOOM_PROMPT_TOKEN_CARRY", "DARKBLOOM_INCREMENTAL_DETOKENIZER", "DARKBLOOM_TTFT_UNSCOPED_TEMPLATE_LOOPS",
        "DARKBLOOM_GEMMA_CONSTRAINT_CACHE", "DARKBLOOM_GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS", "DARKBLOOM_PROVIDER_TELEMETRY_BATCH", "DARKBLOOM_PROVIDER_SCHED_FAIRNESS",
        "DARKBLOOM_PROVIDER_SCHED_FAIRNESS_SHORT_PROMPT_TOKENS", "DARKBLOOM_PROVIDER_SCHED_FAIRNESS_LONG_PROMPT_TOKENS", "DARKBLOOM_PROVIDER_SCHED_FAIRNESS_MAX_LONG_PREFILLS", "DARKBLOOM_COALESCE_TERMINAL_CAPACITY",
        "DARKBLOOM_COALESCE_ADMIT_CAPACITY", "DARKBLOOM_GEMMA4_RECT_ATTENTION", "DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER", "DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC",
        "DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE", "DARKBLOOM_PREFIX_CACHE_SSD_PINNED_RECOVERY_SCAN", "DARKBLOOM_PREFIX_CACHE_SSD_ELEVATED_STAGE", "DARKBLOOM_PAIR_CACHE_ADVERTISEMENT",
        "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED", "DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL", "DARKBLOOM_CBV2_HYBRID_PREFIX_DEDUP", "DARKBLOOM_CBV2_IDLE_ALLOCATOR_CACHE_TRIM",
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR", "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_CACHE_HIGH_MB", "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_COOLDOWN_MS", "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_RESOURCE_HIGH_PERCENT",
        "DARKBLOOM_CBV2_PAGED_ALLOCATOR_V2", "DARKBLOOM_CBV2_PAGED_SEGMENT_BINDING_CACHE", "DARKBLOOM_PREFIX_CACHE_FAST_ROW_ENCODE", "DARKBLOOM_GEMMA4_VISION_POS_GATHER",
        "DARKBLOOM_CBV2_CHAIN_PAST_DEFERRED_WAITERS", "DARKBLOOM_CBV2_MTP_MIXED_CARRY_ROUNDS", "DARKBLOOM_HARDWARE_TELEMETRY", "DARKBLOOM_STREAM_ERROR_ARCH_V2",
        "DARKBLOOM_QWEN4_QSA_TOPK_COMPACT_DESC", "DARKBLOOM_CBV2_MTP_WIDTH_LEARNING", "DARKBLOOM_CBV2_MTP_EARLY_DRAFTS", "DARKBLOOM_CBV2_HYBRID_RADIX_SYNTHESIS",
        "DARKBLOOM_MULTI_MODEL_SPECULATIVE_DRAFTS", "DARKBLOOM_CBV2_PACKED_PREFILL_MIXED_SAMPLE", "DARKBLOOM_CBV2_ENGINE_PROFILE", "DARKBLOOM_DEEPSEEK_V4_SINK_FLAG_CACHE",
        "DARKBLOOM_GLM5NEXT_DECODE_CB_OPS", "DARKBLOOM_GLM5NEXT_MTP_CB_OPS", "DARKBLOOM_INKLING2_MTP_MAX_DRAFT", "DARKBLOOM_MIMO_V26_DECODE_CB_OPS",
        "DARKBLOOM_MIMO_V26_MTP_CB_OPS", "DARKBLOOM_MUSE_GLIMMER_DECODE_CB_OPS", "DARKBLOOM_MUSE_GLIMMER_MTP_CB_OPS",
        "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY", "DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION", "DARKBLOOM_QWEN4_NEAR_END_CHECKPOINT", "DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER",
        "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128", "DARKBLOOM_QWEN3VL_FUSED_SDPA_72", "DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16", "DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D",
        "DARKBLOOM_DEEPSEEK_INDEXER_NAX", "DARKBLOOM_RESIDUAL_RMS_NORM_M4", "DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION", "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_PAGED_MTP_MULTI_QUERY", "DARKBLOOM_CBV2_PAGED_ROWS_SDPA_PARTITION", "DARKBLOOM_QWEN4_QSA_DECODE_QK_DC32", "DARKBLOOM_QWEN4_QSA_INDEXER_NAX_SKIP_MASKED",
    ]
    static let expectedServiceOnlyKeys = [
        "DARKBLOOM_DRAIN_TIMEOUT_SECONDS", "DARKBLOOM_PREFIX_CACHE", "DARKBLOOM_PREFIX_CACHE_MEMORY", "DARKBLOOM_ZDR_PREFIX_CACHE_RAM",
        "DARKBLOOM_ZDR_PREFIX_CACHE_RAM_MAX_MB", "DARKBLOOM_PREFIX_CACHE_DISK_GB", "DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY", "DARKBLOOM_MLX_RESOURCE_DEBUG",
        "DARKBLOOM_CBV2_PAGED_KV", "DARKBLOOM_CBV2_KV_QUANTIZATION", "DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION", "DARKBLOOM_CBV2_MTP",
        "DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS", "DARKBLOOM_CONSTRAINT_SPANS", "DARKBLOOM_CBV2_MTP_GRAMMAR", "DARKBLOOM_KV_BACKEND_GUARD",
        "DARKBLOOM_MLX_CACHE_LIMIT_GB", "DARKBLOOM_MLX_MEMORY_RESERVE_GB", "DARKBLOOM_R2_CDN_URL", "DARKBLOOM_CLUSTER_LOCAL_UPDATE_RESTART",
        "DARKBLOOM_CLUSTER_MEMORY_REFUSAL_REPLAN", "DARKBLOOM_CLUSTER_JOURNAL_AUTO_RECOVER", "DARKBLOOM_CLUSTER_UPDATE_REPLAN_GUARD", "DARKBLOOM_SERVING_VOLUME_CHECK",
        "DARKBLOOM_PROVIDER_PRESSURE_PROTOCOL", "DARKBLOOM_PROVIDER_PRESSURE_SIGNALS",
        "DARKBLOOM_PROVIDER_OOM_CONTAINMENT", "DARKBLOOM_PROVIDER_ADMISSION_CONTROL",
    ]
    static let expectedQwen4Keys = [
        "DARKBLOOM_QWEN4_BATCHED_QSA", "DARKBLOOM_QWEN4_MULTIROW", "DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL", "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS",
        "DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB", "DARKBLOOM_QWEN4_MULTIROW_BANK", "DARKBLOOM_QWEN4_MULTIROW_DENSE", "DARKBLOOM_QWEN4_MULTIROW_LAYER_ASYNC",
        "DARKBLOOM_QWEN4_ROUTER_WIDE", "DARKBLOOM_QWEN4_QMV_INTERLEAVE", "DARKBLOOM_QWEN4_GDN_ROW_BATCH", "DARKBLOOM_CBV2_PAGED_SHARED_ROW_TRANSFERS",
        "DARKBLOOM_QWEN4_MULTIROW_GDN_STEP", "DARKBLOOM_QWEN4_MULTIROW_MOE_FOLDS", "DARKBLOOM_QWEN4_MULTIROW_QSA_FOLDS", "DARKBLOOM_QWEN4_MULTIROW_QMV_GROUPED",
        "DARKBLOOM_QWEN4_INDEX_ROW_BATCH", "DARKBLOOM_QWEN4_MULTIROW_ROUTER_GEMV", "DARKBLOOM_QWEN4_MULTIROW_MOE_ROUTER_LAUNCH", "DARKBLOOM_QWEN4_MULTIROW_MOE_ROWS_ADJACENT",
        "DARKBLOOM_QWEN4_MULTIROW_QMV_MULTI_TOKEN", "DARKBLOOM_QWEN4_HEAD_MULTIROW", "DARKBLOOM_QWEN4_GDN_ROW_STATES", "DARKBLOOM_CBV2_PAGED_ROWS_SDPA",
        "DARKBLOOM_QWEN4_MTP_COHORTS", "DARKBLOOM_QWEN4_MTP_ROW_WIDTHS", "DARKBLOOM_QWEN4_MTP_COHORT_DRAFTS", "DARKBLOOM_QWEN4_MTP_ORDINARY_HISTORY",
        "DARKBLOOM_QWEN4_MTP_CB_OPS", "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_CAP", "DARKBLOOM_QWEN4_MTP_GRAMMAR", "DARKBLOOM_QWEN4_MTP_STOP_STRINGS",
        "DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS", "DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE", "DARKBLOOM_CBV2_MTP_COLD_REFRESH", "DARKBLOOM_QWEN4_MTP_CHAINED_BASELINE",
        "DARKBLOOM_CBV2_MTP_CHAINED_PROBE", "DARKBLOOM_QWEN4_MTP_D3_BUMP", "DARKBLOOM_QWEN4_MTP_COPY_ROUNDS_AS_SAMPLES", "DARKBLOOM_QWEN4_MTP_CONTEXT_COPY",
        "DARKBLOOM_QWEN4_MTP_COST_REFRESH", "DARKBLOOM_QWEN4_MTP_PRIME_TOKENS", "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB", "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_ALL",
        "DARKBLOOM_QWEN4_MTP_PREFOLD", "DARKBLOOM_QWEN4_DECODE_CB_OPS", "DARKBLOOM_QWEN4_ROW_OWNED_ROUTER", "DARKBLOOM_QWEN4_FUSED_ROUTER",
        "DARKBLOOM_QWEN4_ROUTER_GEMV", "DARKBLOOM_QWEN4_MOE_DECODE_FOLDS", "DARKBLOOM_QWEN4_MOE_FOLD_FRONT", "DARKBLOOM_QWEN4_MOE_FOLD_COMBINE",
        "DARKBLOOM_QWEN4_MOE_FOLD_TAIL", "DARKBLOOM_QWEN4_MOE_FOLD_ROUTED", "DARKBLOOM_QWEN4_MOE_FOLD_ROUTER", "DARKBLOOM_QWEN4_MOE_FRONT_SPLIT",
        "DARKBLOOM_QWEN4_MOE_TAIL_PARALLEL", "DARKBLOOM_QWEN4_SHARED_SWIGLU", "DARKBLOOM_QWEN4_COMPILED_MOE", "DARKBLOOM_QWEN4_COMPILED_GDN",
        "DARKBLOOM_QWEN4_GDN_FUSED_CONV", "DARKBLOOM_QWEN4_GDN_FUSED_QK", "DARKBLOOM_QWEN4_GDN_FUSED_NORM", "DARKBLOOM_QWEN4_GDN_FUSED_GATES",
        "DARKBLOOM_QWEN4_GDN_FUSED_STEP", "DARKBLOOM_QWEN4_GDN_FUSED_VERIFY", "DARKBLOOM_QWEN4_RMSNORM_KERNEL", "DARKBLOOM_QWEN4_QSA_QK_KERNEL",
        "DARKBLOOM_QWEN4_INDEX_QUERY_KERNEL", "DARKBLOOM_QWEN4_QSA_PROJECTION_FOLD", "DARKBLOOM_QWEN4_VERIFY_CAUSAL_SDPA", "DARKBLOOM_QWEN4_QMV_KSPLIT",
        "DARKBLOOM_QWEN4_QMV_TOKEN_MINOR", "DARKBLOOM_QWEN4_QMV_TOKEN_GROUPED", "DARKBLOOM_QWEN4_HC_FUSED", "DARKBLOOM_QWEN4_HC_TWO_LAUNCH",
        "DARKBLOOM_QWEN4_HC_TOKEN_GROUPED", "DARKBLOOM_QWEN4_HC_FUSE_RESIDUAL", "DARKBLOOM_QWEN4_HC_WIDE_SPLIT", "DARKBLOOM_QWEN4_HC_SPLIT",
        "DARKBLOOM_QWEN4_EXACT_SHARED_GATE", "DARKBLOOM_QWEN4_QMV_MULTI_GROUPED", "DARKBLOOM_QWEN4_QMV_SPLIT_WINDOW", "DARKBLOOM_QWEN4_MOE_TAIL_LANE_COMBINE",
        "DARKBLOOM_QWEN4_MOE_FRONT_EARLY_RANKS", "DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK", "DARKBLOOM_QWEN4_HC_PREFILL", "DARKBLOOM_QWEN4_HC_PREFILL_NAX",
        "DARKBLOOM_QWEN4_QSA_NAX", "DARKBLOOM_QWEN4_QSA_INDEXER_NAX", "DARKBLOOM_QWEN4_GDN_PIPELINED", "DARKBLOOM_QWEN4_QSA_PREFILL_STRIDED_KV",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR", "DARKBLOOM_QWEN4_GDN_PACKED", "DARKBLOOM_QWEN4_A3B_PREFILL_TILES", "DARKBLOOM_QWEN4_MOE_PREFILL",
        "DARKBLOOM_QWEN4_GDN_PREFILL_FOLD", "DARKBLOOM_QWEN4_QSA_ONE_WARP", "DARKBLOOM_QWEN4_QSA_KEY_MAJOR", "DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL_PREFILL",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR_GROW", "DARKBLOOM_QWEN4_WIDE_PREFILL", "DARKBLOOM_QWEN4_PLE_GPU_GATHER", "DARKBLOOM_QWEN4_PLE_MADVISE",
        "DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK", "DARKBLOOM_RESPONSES_TEXT_FORMAT", "DARKBLOOM_QWEN4_MULTIROW_QMV_SPLIT_WINDOW", "DARKBLOOM_QWEN4_QSA_PAGED_SELECTED",
        "DARKBLOOM_QWEN4_PAGED_SELECTED_GATHER_BOUND", "DARKBLOOM_QWEN4_QSA_PARALLEL_SCORES", "DARKBLOOM_QWEN4_QSA_PARALLEL_FULL_KV", "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS",
        "DARKBLOOM_QWEN4_AFFINE_QMM", "DARKBLOOM_QWEN4_AFFINE_INJECT_PAD", "DARKBLOOM_QWEN4_AFFINE_QMV", "DARKBLOOM_QWEN4_GATHER_QMM",
        "DARKBLOOM_QWEN4_BF16_HIDDEN", "DARKBLOOM_QWEN4_FUSE_ELEMENTWISE", "DARKBLOOM_QWEN4_GDN_BLOCKED", "DARKBLOOM_QWEN4_GDN_STACKED_VERIFY",
        "DARKBLOOM_QWEN4_HC_COMPILE", "DARKBLOOM_QWEN4_HC_HYBRID", "DARKBLOOM_QWEN4_NATIVE_QSA", "DARKBLOOM_QWEN4_QSA_INDEXER",
        "DARKBLOOM_QWEN4_QSA_TOPK", "DARKBLOOM_QWEN4_QSA_STEEL", "DARKBLOOM_QWEN4_QSA_INDEX_CAPACITY", "DARKBLOOM_QWEN4_QSA_VERIFY_GATHER",
        "DARKBLOOM_QWEN4_PLE_DEFERRED", "DARKBLOOM_QWEN4_PLE_GATHER", "DARKBLOOM_QWEN4_WEIGHTED_UNSORT", "DARKBLOOM_QWEN4_EXACT_HEAD",
        "DARKBLOOM_QWEN4_LAYER_ASYNC", "DARKBLOOM_QWEN4_GDN_VEC_STATE", "DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL", "DARKBLOOM_QWEN4_MTP_EARLY_DRAFTS",
        "DARKBLOOM_QWEN4_HC_RPT8", "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE", "DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH", "DARKBLOOM_QWEN4_CPU_PRERAMP",
        "DARKBLOOM_QWEN4_QSA_DECODE_SELECTOR", "DARKBLOOM_QWEN4_QSA_SELECTOR_V2", "DARKBLOOM_QWEN4_QSA_SCORE_BALANCE", "DARKBLOOM_QWEN4_QSA_GATHER_V2",
        "DARKBLOOM_QWEN4_MIRROR_BOUNDED", "DARKBLOOM_QWEN4_INDEX_CAPACITY_V2", "DARKBLOOM_QWEN4_QSA_FUSED_GATHER", "DARKBLOOM_QWEN4_QSA_DECODE_CORE",
        "DARKBLOOM_QWEN4_QSA_DECODE_QK", "DARKBLOOM_QWEN4_QMV_TILE", "DARKBLOOM_QWEN4_HEAD_TILE", "DARKBLOOM_QWEN4_QSA_TILE",
        "DARKBLOOM_QWEN4_QSA_COMPACT_VERIFY", "DARKBLOOM_QWEN4_MOE_WINDOW_ROWS_ADJACENT", "DARKBLOOM_QWEN4_RMSNORM_SG", "DARKBLOOM_QWEN4_PLE_ID_KERNEL",
        "DARKBLOOM_QWEN4_GREEDY_PICK", "DARKBLOOM_QWEN4_MTP_HISTORY_COMPACT", "DARKBLOOM_QWEN4_MIXED_DENSE_ROWS", "DARKBLOOM_QWEN4_HC_ACT_ONCE",
        "DARKBLOOM_QWEN4_GATHER_CAPACITY", "DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP", "DARKBLOOM_QWEN4_MOE_NAX_GATEUP", "DARKBLOOM_QWEN4_MOE_NAX_ROWMAP",
        "DARKBLOOM_QWEN4_MOE_NAX_SWIGLU", "DARKBLOOM_QWEN4_MOE_NAX_DOWN", "DARKBLOOM_QWEN4_QSA_INDEXER_STAGED", "DARKBLOOM_QWEN4_QSA_TOPK_COMPACT",
        "DARKBLOOM_QWEN4_GDN_PREFILL_MODULE", "DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT", "DARKBLOOM_QWEN4_GDN_PREFILL_PREWORK", "DARKBLOOM_QWEN4_MTP_GRAMMAR_PAIR",
        "DARKBLOOM_QWEN4_MTP_STEP_COMPACT", "DARKBLOOM_QWEN4_MTP_STEP_HISTORY_STORAGE", "DARKBLOOM_QWEN4_SAMPLER_FUSED", "DARKBLOOM_QWEN4_TOPK_FIRST_DRAW",
        "DARKBLOOM_QWEN4_PREFILL_MIRROR_RELEASE", "DARKBLOOM_QWEN4_HC_FOLD", "DARKBLOOM_QWEN4_QMV_NARROW_TILE", "DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH",
        "DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH", "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH", "DARKBLOOM_QWEN4_DENSE_DECODE_READ", "DARKBLOOM_QWEN4_DENSE_ROWS_READ",
        "DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE", "DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT", "DARKBLOOM_QWEN4_IDLE_WAKE", "DARKBLOOM_QWEN4_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_QWEN4_IDLE_WAKE_COALESCE", "DARKBLOOM_QWEN4_QSA_SCORE_TILE", "DARKBLOOM_QWEN4_PREFILL_GATHER_SCRATCH", "DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS",
        "DARKBLOOM_QWEN4_PREFILL_STATE_TIE", "DARKBLOOM_QWEN4_MTP_STATE_SPECS", "DARKBLOOM_QWEN4_MTP_DECLARE_NATIVE", "DARKBLOOM_QWEN4_MTP_BACKLOG_MIRROR_COUPLED",
        "DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE", "DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT", "DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED", "DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION",
        "DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT", "DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF", "DARKBLOOM_QWEN4_AUTO_CALL_CHECK", "DARKBLOOM_QWEN4_AUTO_CALL_RETRY",
        "DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS",
        "DARKBLOOM_QWEN4_CHECKPOINT_GRID", "DARKBLOOM_QWEN4_CHECKPOINT_DUAL_TIER", "DARKBLOOM_QWEN4_MTP_RESTORE_HOST", "DARKBLOOM_QWEN4_MTP_SHORT_PRIME",
        "DARKBLOOM_QWEN4_MTP_TAIL_V2", "DARKBLOOM_QWEN4_MTP_TRIM_BACKLOG", "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB", "DARKBLOOM_CBV2_AUX_VM_PAGES",
        "DARKBLOOM_CBV2_LEAF_FIRST", "DARKBLOOM_CBV2_MANIFEST_BOUNDS", "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX",
    ]
    static let expectedSpecialKeys = [
        "DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION", "MLX_GATHER_QMM_EXPERT_SLICES", "DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL",
        "DARKBLOOM_CAPACITY_HEARTBEAT_MS", "DARKBLOOM_PREFIX_CACHE_STATS_INTERVAL_SECS",
    ]
    static let expectedNetworkKeys = [
        "DARKBLOOM_QWEN4_CHIP_TIERS", "DARKBLOOM_QWEN4_TIER_CONCURRENCY",
    ]
    static let expectedWatchdogKeys = [
        "DARKBLOOM_NO_UPDATE_CHECK", "DARKBLOOM_STATE_FILE", "DARKBLOOM_WATCHDOG_STATE", "DARKBLOOM_KV_BACKEND_GUARD",
    ]

    @Test func frozenExpectedKeySnapshotMatchesRegistry() {
        #expect(Self.expectedInferenceKeys.count == 339)
        #expect(Self.expectedServiceOnlyKeys.count == 28)
        #expect(Self.expectedQwen4Keys.count == 216)
        #expect(Self.expectedSpecialKeys.count == 5)
        #expect(Self.expectedNetworkKeys.count == 2)
        #expect(Self.expectedWatchdogKeys.count == 4)
        let expectedInference = Set(Self.expectedInferenceKeys)
        let expectedProvider = expectedInference
            .union(Self.expectedServiceOnlyKeys)
            .union(Self.expectedQwen4Keys)
            .union(Self.expectedSpecialKeys)
            .union(Self.expectedNetworkKeys)
        let expectedWatchdog = Set(Self.expectedWatchdogKeys)
        let expectedAll = expectedProvider.union(expectedWatchdog)
        #expect(expectedAll.count == 593)
        #expect(Set(LaunchAgentForwardingRegistry.providerInferenceKeys) == expectedInference)
        #expect(LaunchAgentForwardingRegistry.providerInferenceKeys.count == 339)
        #expect(Set(LaunchAgent.inferencePassthroughEnvKeys) == expectedInference)
        #expect(LaunchAgent.inferencePassthroughEnvKeys.count == 339)
        #expect(Set(LaunchAgent.passthroughEnvKeys) == expectedInference.union(Self.expectedServiceOnlyKeys))
        #expect(LaunchAgent.passthroughEnvKeys.count == 367)
        #expect(Set(LaunchAgentForwardingRegistry.providerServiceKeys)
            == expectedInference.union(Self.expectedServiceOnlyKeys))
        #expect(LaunchAgentForwardingRegistry.providerServiceKeys.count == 367)
        #expect(Set(LaunchAgentForwardingRegistry.providerServiceEntries.map(\.key)) == expectedProvider)
        #expect(LaunchAgentForwardingRegistry.providerServiceEntries.count == 590)
        #expect(Set(LaunchAgentForwardingRegistry.watchdogKeys) == expectedWatchdog)
        #expect(WatchdogAgent.passthroughEnvKeys == Self.expectedWatchdogKeys)
        #expect(LaunchAgentForwardingRegistry.watchdogEntries.count == 4)
        #expect(Set(LaunchAgentForwardingRegistry.entries.map(\.key)) == expectedAll)
        #expect(LaunchAgentForwardingRegistry.entries.count == 594)
        #expect(LaunchAgentForwardingRegistry.providerServiceEntries.filter { $0.rule == .restoringQwen4 }
            .map(\.key).sorted() == Self.expectedQwen4Keys.sorted())
        let specialRuleKeys = Set(LaunchAgentForwardingRegistry.providerServiceEntries.filter {
            switch $0.rule {
            case .exactValues, .verbatim, .qwen4NgramResidency, .canonicalAvailability,
                 .singleMacMixedPrefill, .boundedInteger:
                return true
            default:
                return false
            }
        }.map(\.key))
        let expectedSpecialRuleKeys = Set([
            EngineV2Factory.qwen4A3BStripeKey,
            "DARKBLOOM_GEMMA4_NAX_ROW_MAP",
            ToolSchemaNormalization.passthroughEnvironmentKey,
            SystemMemory.availabilityEnvironmentKey,
            Qwen4NgramResidency.environmentKey,
            AppAttestWorkerSelection.qualificationEnvironment,
            GemmaOptimizationEnvironment.safeR1Key,
            MixedPrefillPolicy.modelKey,
            CapacityHeartbeatThrottle.environmentKey,
            PrefixCachePolicy.statsIntervalEnvironmentFlag,
        ]).union(LaunchAgentForwardingRegistry.exactInferenceOverrides)
        #expect(specialRuleKeys == expectedSpecialRuleKeys)
        #expect(Set(LaunchAgentForwardingRegistry.providerServiceEntries.filter {
            $0.rule == .qwen4NetworkPolicy
        }.map(\.key)) == Set(Self.expectedNetworkKeys))
    }
    private static func plistEnvironment(
        programArguments: [String] = ["/test/darkbloom", "start", "--foreground"],
        environment: [String: String],
        label: String = LaunchAgent.label
    ) throws -> [String: String] {
        let plist = LaunchAgent.makeServicePlist(
            label: label, programArguments: programArguments,
            logPath: "/test/provider.log", environment: environment)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return decoded["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    private static func watchdogPlistEnvironment(_ environment: [String: String]) throws -> [String: String] {
        let plist = WatchdogAgent.makeWatchdogPlist(
            label: "io.darkbloom.watchdog.test",
            programArguments: ["/test/darkbloom", "watchdog"],
            logPath: "/test/watchdog.log",
            environment: environment)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return decoded["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    private static func provider(_ environment: [String: String]) -> [String: String] {
        LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)
    }

    @Test func registryClassifiesEverySwitchOnce() {
        let providerEntries = LaunchAgentForwardingRegistry.providerServiceEntries
        let providerKeys = providerEntries.map(\.key)
        #expect(Set(providerKeys).count == providerKeys.count)
        #expect(Set(LaunchAgent.passthroughEnvKeys).isSubset(of: Set(providerKeys)))
        #expect(Set(LaunchAgentForwardingRegistry.providerServiceKeys).isSubset(of: Set(providerKeys)))
        #expect(Set(LaunchAgent.inferencePassthroughEnvKeys).isSubset(of: Set(LaunchAgent.passthroughEnvKeys)))
        #expect(Set(LaunchAgentForwardingRegistry.providerInferenceKeys)
            .isSubset(of: Set(LaunchAgentForwardingRegistry.providerServiceKeys)))
        #expect(Set(LaunchAgentForwardingRegistry.watchdogEntries.map(\.key)).count
            == LaunchAgentForwardingRegistry.watchdogEntries.count)
        #expect(WatchdogAgent.passthroughEnvKeys == LaunchAgentForwardingRegistry.watchdogKeys)
        #expect(Set(providerKeys).intersection(LaunchAgentForwardingRegistry.watchdogKeys)
            == ["DARKBLOOM_KV_BACKEND_GUARD"])

        for key in Qwen4KillSwitches.all.map(\.key) {
            #expect(LaunchAgentForwardingRegistry.entry(for: key)?.rule == .restoringQwen4, "\(key)")
            #expect(!LaunchAgentForwardingRegistry.providerServiceKeys.contains(key), "\(key)")
        }
        for key in Gemma4KillSwitches.all.map(\.key) {
            let entry = LaunchAgentForwardingRegistry.entry(for: key)
            #expect(entry?.destination == .providerService, "\(key)")
            if key == "DARKBLOOM_GEMMA4_NAX_ROW_MAP" {
                #expect(entry?.rule == .verbatim, "\(key)")
            } else {
                #expect(entry?.rule == .exactValue, "\(key)")
            }
        }
        for key in ["DARKBLOOM_QWEN4_CHIP_TIERS", "DARKBLOOM_QWEN4_TIER_CONCURRENCY"] {
            #expect(LaunchAgentForwardingRegistry.entry(for: key)?.rule == .qwen4NetworkPolicy, "\(key)")
        }
        #expect(LaunchAgentForwardingRegistry.entry(for: EngineV2Factory.qwen4A3BStripeKey)?.rule
            == .exactValues(EngineV2Factory.reviewedPrefillStripes))
        #expect(LaunchAgentForwardingRegistry.entry(for: SystemMemory.availabilityEnvironmentKey)?.rule
            == .canonicalAvailability)
        #expect(LaunchAgentForwardingRegistry.entry(for: Qwen4NgramResidency.environmentKey)?.rule
            == .qwen4NgramResidency)
        #expect(LaunchAgentForwardingRegistry.entry(for: Qwen4NgramResidency.residencyEnvironmentKey)?.rule
            == .exactValue)
        #expect(LaunchAgentForwardingRegistry.entry(for: AppAttestWorkerSelection.qualificationEnvironment)?.rule
            == .exactValues(["1"]))
        #expect(LaunchAgentForwardingRegistry.entry(for: GemmaOptimizationEnvironment.safeR1Key)?.rule
            == .exactValues(["1"]))
        #expect(LaunchAgentForwardingRegistry.entry(for: MixedPrefillPolicy.modelKey)?.rule
            == .singleMacMixedPrefill)
        #expect(LaunchAgent.passthroughEnvKeys.contains("DARKBLOOM_KV_BACKEND_GUARD"))
        #expect(WatchdogAgent.passthroughEnvKeys.contains("DARKBLOOM_KV_BACKEND_GUARD"))
    }

    @Test func allocatorGovernorRequiresOperatorOptIn() throws {
        let key = "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR"
        let tuning = ["\(key)_CACHE_HIGH_MB": "64", "\(key)_RESOURCE_HIGH_PERCENT": "95", "\(key)_COOLDOWN_MS": "0"]
        #expect(try Self.plistEnvironment(environment: [:])[key] == nil)
        let tuned = try Self.plistEnvironment(environment: tuning)
        #expect(tuned[key] == nil)
        for (name, value) in tuning { #expect(tuned[name] == value) }
        #expect(try Self.plistEnvironment(environment: [key: "1"])[key] == "1")
    }

    @Test func everyExactProviderSwitchForwardsExactValueAndOffWord() throws {
        let entries = LaunchAgentForwardingRegistry.providerServiceEntries.filter { $0.rule == .exactValue }
        #expect(!entries.isEmpty)
        let values = ["0", "off", "OFF", " false ", "no", "1", "true", "on", "yes", "custom", " 0 "]
        for entry in entries {
            for value in values {
                #expect(Self.provider([entry.key: value]) == [entry.key: value], "\(entry.key)=\(value)")
            }
            #expect(Self.provider([entry.key: ""])[entry.key] == nil, "\(entry.key)=empty")
            #expect(Self.provider([:])[entry.key] == nil, "\(entry.key)=absent")
        }

        var environment: [String: String] = [:]
        let cycle = ["0", "off", "1", "on", "custom", " false "]
        for (index, entry) in entries.enumerated() {
            environment[entry.key] = cycle[index % cycle.count]
        }
        #expect(Self.provider(environment) == environment)
        #expect(try Self.plistEnvironment(environment: environment) == environment)

        var empties: [String: String] = [:]
        for entry in entries { empties[entry.key] = "" }
        #expect(Self.provider(empties).isEmpty)
        #expect(try Self.plistEnvironment(environment: empties).isEmpty)
    }

    @Test func everyQwen4KillSwitchForwardsOnlyRestoringValues() throws {
        let entries = LaunchAgentForwardingRegistry.providerServiceEntries.filter { $0.rule == .restoringQwen4 }
        #expect(entries.count == Qwen4KillSwitches.all.count)
        for entry in entries {
            guard let kill = Qwen4KillSwitches.byKey[entry.key] else {
                Issue.record("missing Qwen4 kill switch entry for \(entry.key)")
                continue
            }
            for restoring in kill.restoringValues {
                #expect(Self.provider([kill.key: restoring]) == [kill.key: restoring],
                    "\(kill.key)=\(restoring)")
            }
            let opposite = kill.restoringValue == "1" ? "0" : "1"
            let binaryStorageOverrides: Set<String> = [
                "DARKBLOOM_CBV2_AUX_VM_PAGES", "DARKBLOOM_CBV2_LEAF_FIRST",
                "DARKBLOOM_CBV2_MANIFEST_BOUNDS", "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX",
            ]
            for rejected in [opposite, "", "2", "4096", "invalid"] where !kill.restoringValues.contains(rejected) {
                if kill.key == "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB", ["1", "2"].contains(rejected) { continue }
                if binaryStorageOverrides.contains(kill.key), rejected == "1" { continue }
                #expect(Self.provider([kill.key: rejected])[kill.key] == nil, "\(kill.key)=\(rejected)")
            }
            for word in ["off", " OFF ", "false", "no"] {
                let forwarded = Self.provider([kill.key: word])[kill.key]
                #expect(forwarded == (kill.restore == .offWord ? word : nil), "\(kill.key)=\(word)")
            }
            for word in ["on", " TRUE ", "yes"] {
                let forwarded = Self.provider([kill.key: word])[kill.key]
                #expect(forwarded == (kill.restore == .onWord ? word : nil), "\(kill.key)=\(word)")
            }
        }

        var environment: [String: String] = [:]
        for kill in Qwen4KillSwitches.all { environment[kill.key] = kill.restoringValue }
        #expect(Self.provider(environment) == environment)
        #expect(try Self.plistEnvironment(environment: environment) == environment)
    }

    @Test func qwen4NetworkPolicySwitchesForwardOnlyParserAcceptedValues() throws {
        let tiersKey = "DARKBLOOM_QWEN4_CHIP_TIERS"
        let concurrencyKey = "DARKBLOOM_QWEN4_TIER_CONCURRENCY"
        for raw in ["ultra", " ULTRA ", "\tultra\n"] {
            let parsed = Qwen4NetworkPolicy.tiers(raw)
            #expect(parsed.rejected == nil && parsed.tiers == .ultraOnly, "\(raw)")
            #expect(Self.provider([tiersKey: raw])[tiersKey] == "ultra", "\(raw)")
        }
        for raw in ["max", "off", "1", "ultra,max", ""] {
            let parsed = Qwen4NetworkPolicy.tiers(raw)
            #expect(parsed.rejected != nil || raw.isEmpty, "\(raw)")
            #expect(Self.provider([tiersKey: raw])[tiersKey] == nil, "\(raw)")
        }
        for raw in ["off", " OFF ", "1", "2", "3", " 4 "] {
            let parsed = Qwen4NetworkPolicy.ceiling(raw, base: 4)
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            #expect(parsed.rejected == nil, "\(raw)")
            #expect(Self.provider([concurrencyKey: raw])[concurrencyKey] == normalized, "\(raw)")
            #expect(Qwen4NetworkPolicy.ceiling(normalized, base: 4).ceiling == parsed.ceiling, "\(raw)")
        }
        for raw in ["0", "5", "6", "-1", "custom", "1.5", ""] {
            let parsed = Qwen4NetworkPolicy.ceiling(raw, base: 4)
            #expect(parsed.rejected != nil || raw.isEmpty, "\(raw)")
            #expect(Self.provider([concurrencyKey: raw])[concurrencyKey] == nil, "\(raw)")
        }
        let accepted = [tiersKey: " ULTRA ", concurrencyKey: " OFF "]
        let expected = [tiersKey: "ultra", concurrencyKey: "off"]
        #expect(Self.provider(accepted) == expected)
        #expect(try Self.plistEnvironment(environment: accepted) == expected)
    }

    @Test func reviewedStripeValuesForwardAndOffWordsDoNot() throws {
        let key = EngineV2Factory.qwen4A3BStripeKey
        for width in EngineV2Factory.reviewedPrefillStripes {
            #expect(Self.provider([key: width]) == [key: width], "\(width)")
            #expect(try Self.plistEnvironment(environment: [key: width]) == [key: width], "\(width)")
            #expect(EngineV2Factory.qwen4A3BStripeOverride(
                modelType: "qwen4_moe", environment: [key: width]) == width, "\(width)")
        }
        for invalid in ["off", "false", "true", "1", "512", "1024", "16384", " 2048 ", "02048", ""] {
            #expect(Self.provider([key: invalid])[key] == nil, "\(invalid)")
            #expect(try Self.plistEnvironment(environment: [key: invalid])[key] == nil, "\(invalid)")
            #expect(EngineV2Factory.qwen4A3BStripeOverride(
                modelType: "qwen4_moe", environment: [key: invalid]) == nil, "\(invalid)")
        }
    }

    @Test func verbatimRowMapPreservesEmptyAndEveryExplicitValue() throws {
        let key = "DARKBLOOM_GEMMA4_NAX_ROW_MAP"
        for value in ["", "0", "1", "off", "on", "custom"] {
            #expect(Self.provider([key: value]) == [key: value], "\(value)")
            #expect(try Self.plistEnvironment(environment: [key: value]) == [key: value], "\(value)")
        }
        #expect(Self.provider([:])[key] == nil)
    }

    @Test func memoryAvailabilityMatchesForegroundAndIsCanonicalInService() throws {
        let key = SystemMemory.availabilityEnvironmentKey
        for value in ["", "reclaimable", " FREE-ONLY ", "typo"] {
            let foreground = [key: value]
            let daemon = Self.provider(foreground)
            let expected = SystemMemory.AvailabilityPolicy.resolve(value)
            #expect(SystemMemory.AvailabilityPolicy.resolve(daemon[key])
                == SystemMemory.AvailabilityPolicy.resolve(foreground[key]), "\(value)")
            #expect(daemon[key] == expected.rawValue, "\(value)")
            #expect(try Self.plistEnvironment(environment: foreground)[key] == expected.rawValue, "\(value)")
        }
        #expect(Self.provider([:])[key] == nil)
    }

    @Test func qwen4NgramResidencyForwardsOperatorValueUnlessProjected() throws {
        let switchKey = Qwen4NgramResidency.environmentKey
        let residencyKey = Qwen4NgramResidency.residencyEnvironmentKey
        #expect(switchKey != residencyKey)
        for key in [switchKey, residencyKey] {
            for value in ["0", "1", "off", "on", "custom"] {
                #expect(Self.provider([key: value]) == [key: value], "\(key)=\(value)")
            }
        }
        let projected = LaunchAgent.passthroughEnvironment(
            from: [switchKey: "1", residencyKey: "ssd"], injected: [], qwen4ResidencyProjected: true)
        #expect(projected[switchKey] == nil)
        #expect(projected[residencyKey] == "ssd")
        let marker = Qwen4NgramResidency.injectedMarkerKey
        #expect(Self.provider([switchKey: "1", marker: "1"])[switchKey] == nil)
        #expect(Self.provider([switchKey: "1", marker: "0"])[switchKey] == "1")
    }

    @Test func workerQualificationAndGemmaDrainForwardOnlyExactOne() throws {
        let workerKey = AppAttestWorkerSelection.qualificationEnvironment
        for value in ["", "0", "false", "true", "yes", "on", " 1 "] {
            #expect(Self.provider([workerKey: value])[workerKey] == nil, "\(value)")
            #expect(try Self.plistEnvironment(environment: [workerKey: value]).isEmpty, "\(value)")
        }
        #expect(Self.provider([workerKey: "1"]) == [workerKey: "1"])
        #expect(try Self.plistEnvironment(environment: [workerKey: "1"]) == [workerKey: "1"])
        #expect(AppAttestWorkerSelection.enabled(in: Self.provider([workerKey: "1"])))

        let drainKey = GemmaOptimizationEnvironment.safeR1Key
        for value in ["", "0", "trust", "on", " TRUE ", "1 "] {
            #expect(Self.provider([drainKey: value])[drainKey] == nil, "\(value)")
            #expect(try Self.plistEnvironment(environment: [drainKey: value]).isEmpty, "\(value)")
        }
        #expect(Self.provider([drainKey: "1"]) == [drainKey: "1"])
        #expect(try Self.plistEnvironment(environment: [drainKey: "1"]) == [drainKey: "1"])
    }

    @Test func mixedPrefillModelEntryIsSingleMacServicePlistOnly() throws {
        let modelKey = MixedPrefillPolicy.modelKey
        let globalKey = MixedPrefillPolicy.globalKey
        let model = "gemma-4-26b-qat-4bit"
        let entry = "\(model)=1024"
        #expect(Self.provider([modelKey: entry])[modelKey] == nil)
        #expect(Self.provider([globalKey: entry])[globalKey] == nil)

        let service = try Self.plistEnvironment(environment: [modelKey: entry])
        #expect(service == [modelKey: entry])
        #expect(MixedPrefillPolicy.resolve(modelID: model, profile: nil, environment: [modelKey: entry]) == 1024)
        #expect(MixedPrefillPolicy.resolve(modelID: model, profile: nil, environment: service) == 1024)

        let cluster = try Self.plistEnvironment(
            programArguments: ["/test/darkbloom", "start", "--foreground", "--cluster-member"],
            environment: [modelKey: entry])
        #expect(cluster.isEmpty)
        let local = try Self.plistEnvironment(
            programArguments: LaunchAgent.localProgramArguments(
                binaryPath: "/test/darkbloom", models: [model], configPath: nil,
                port: 8080, bind: "127.0.0.1", noAuth: false),
            environment: [modelKey: entry])
        #expect(local == [modelKey: entry])
        for invalid in ["", "\(model)=0", "\(model)=512", "\(model)=01024", "other=1024"] {
            #expect(try Self.plistEnvironment(environment: [modelKey: invalid]).isEmpty, "\(invalid)")
        }
    }

    @Test func everyWatchdogSwitchForwardsExactValue() throws {
        for entry in LaunchAgentForwardingRegistry.watchdogEntries {
            #expect(entry.rule == .exactValue)
            #expect(WatchdogAgent.passthroughEnvKeys.contains(entry.key))
            for value in ["0", "1", "off", "true", "/tmp/state.json", " arbitrary "] {
                #expect(WatchdogAgent.passthroughEnvironment(from: [entry.key: value])
                    == [entry.key: value], "\(entry.key)=\(value)")
            }
            #expect(WatchdogAgent.passthroughEnvironment(from: [entry.key: ""])[entry.key] == nil)
        }
        var environment: [String: String] = [:]
        for entry in LaunchAgentForwardingRegistry.watchdogEntries {
            environment[entry.key] = entry.key == "DARKBLOOM_KV_BACKEND_GUARD" ? "/tmp/guard.json" : "1"
        }
        #expect(WatchdogAgent.passthroughEnvironment(from: environment) == environment)
        #expect(try Self.watchdogPlistEnvironment(environment) == environment)
        #expect(WatchdogAgent.passthroughEnvironment(from: ["UNRELATED_SECRET": "x"]).isEmpty)
        #expect(try Self.watchdogPlistEnvironment(["UNRELATED_SECRET": "x"]).isEmpty)
        let guardKey = "DARKBLOOM_KV_BACKEND_GUARD"
        #expect(Self.provider([guardKey: "/tmp/guard.json"]) == [guardKey: "/tmp/guard.json"])
    }

    @Test func everyForwardedSwitchIsDocumented() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(
            atPath: root.appendingPathComponent("docs/reference/configuration.md").path) {
            let parent = root.deletingLastPathComponent()
            if parent.path == root.path { break }
            root = parent
        }
        let config = try String(
            contentsOf: root.appendingPathComponent("docs/reference/configuration.md"), encoding: .utf8)
        let cli = try String(
            contentsOf: root.appendingPathComponent("docs/provider/cli-reference.md"), encoding: .utf8)
        let docs = config + "\n" + cli
        let missing = LaunchAgentForwardingRegistry.entries.map(\.key).filter { !docs.contains($0) }
        #expect(missing.isEmpty, "undocumented forwarded switches: \(missing.sorted().joined(separator: ", "))")
    }
}
