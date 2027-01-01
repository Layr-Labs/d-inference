// Copyright © 2026 Eigen Labs.
import Foundation

/// The reviewed native Qwen4 kill switches an installed service carries.
///
/// The SDK reads each of these once per process (one, `DARKBLOOM_QWEN4_MTP_GRAMMAR`,
/// the provider reads when it builds an engine). Unset, the Qwen4-35B-A3B
/// fast path runs; the listed value restores the earlier path (`0` for most;
/// `1` for the few whose new behaviour is a removal, `Restore.onWord`). An installed
/// service sees only what its plist forwards, so `LaunchAgent.passthroughEnvironment`
/// forwards these switches at restoring values (`restores`) and the explicit
/// bounded storage overrides below. Outside those overrides,
/// a value that turns something on, a diagnostic (token-logging round logs,
/// profilers), an experimental opt-in and a test-only key are
/// never written into the plist. Nor is a shipping profile's value
/// (`SDKFeatureDefaults.shippingSettings`): it is not operator input.
///
/// A reviewed serving profile is a measured runtime. A switch that changes
/// how many rows batch or speculate, or how wide a prompt step is
/// (`changesCapacity`), still drops it, as any other engine override does
/// (`ServingPerformanceProfiles.runtimeOverridesAreAbsent`). The kernel,
/// fusion and depth-policy switches keep it: each restores launches or draft
/// depths that produce the same tokens at the same widths.
public enum Qwen4KillSwitches {
    /// How a switch's restoring value is spelled.
    public enum Restore: Sendable, Equatable {
        /// Exactly `0`: no aliases or tuning values in the service plist.
        case zero
        /// `0`, `false`, `no` or `off`, trimmed and in any case.
        case offWord
        /// `1`, `true`, `yes` or `on`, trimmed and in any case: the switch
        /// brings back what the new path removed.
        case onWord
        /// Exactly this string, as the SDK compares it (`1` for an
        /// inverted-polarity switch, `16` for a width).
        case exactly(String)
        /// Exactly one of these strings, when multiple earlier restoring values
        /// apply across releases or targets (e.g. `4`, `5`, `2` for
        /// `DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS`).
        case oneOf([String])
    }

    public struct Switch: Sendable, Equatable {
        public let key: String
        public let restore: Restore
        /// Throwing it changes how many rows batch or speculate, or how wide a
        /// prompt step is.
        public let changesCapacity: Bool
        /// Unset means on (`1`) for every target; false for the per-model MTP
        /// defaults, whose unset value differs by model and whose `1` forces
        /// a path on for every Qwen4 target.
        public let onByDefault: Bool

        init(_ key: String, _ restore: Restore, capacity: Bool = false, onByDefault: Bool = true) {
            self.key = key
            self.restore = restore
            self.changesCapacity = capacity
            self.onByDefault = onByDefault
        }

        /// The value that restores the earlier path, as tests and docs spell it.
        /// When multiple restoring values exist (`.oneOf`), this is the first listed value.
        public var restoringValue: String {
            switch restore {
            case .zero, .offWord: "0"
            case .onWord: "1"
            case .exactly(let value): value
            case .oneOf(let values): values.first ?? ""
            }
        }

        /// Every canonical restoring spelling for this switch.
        public var restoringValues: [String] {
            switch restore {
            case .zero, .offWord: ["0"]
            case .onWord: ["1"]
            case .exactly(let value): [value]
            case .oneOf(let values): values
            }
        }

        /// Whether `value` restores the earlier path.
        public func restores(_ value: String) -> Bool {
            switch restore {
            case .zero: value == "0"
            case .exactly(let restoring): value == restoring
            case .oneOf(let restoring): restoring.contains(value)
            case .offWord:
                ["0", "false", "no", "off"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            case .onWord:
                ["1", "true", "yes", "on"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        }
    }

    /// The reviewed list. Some keys are read only by SDK integrations newer
    /// than the provider's pin (the configuration reference marks them);
    /// forwarding them to an older SDK is inert.
    public static let all: [Switch] = [
        Switch("DARKBLOOM_QWEN4_CHECKPOINT_GRID", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_CHECKPOINT_DUAL_TIER", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_RESTORE_HOST", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_SHORT_PRIME", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_TAIL_V2", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_TRIM_BACKLOG", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB", .zero, onByDefault: false),
        Switch("DARKBLOOM_CBV2_AUX_VM_PAGES", .zero, onByDefault: false),
        Switch("DARKBLOOM_CBV2_LEAF_FIRST", .zero, onByDefault: false),
        Switch("DARKBLOOM_CBV2_MANIFEST_BOUNDS", .zero, onByDefault: false),
        Switch("DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX", .zero, onByDefault: false),
        // Exact multirow and batching.
        Switch("DARKBLOOM_QWEN4_BATCHED_QSA", .zero, capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MULTIROW", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL", .offWord, capacity: true),
        // A3B defaults to two layers per mixed turn. Whole-chunk execution
        // changes when decode resumes, not the token grid or row reservation.
        Switch("DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS", .oneOf(["0", "2"]), onByDefault: false),
        // Segment granularity changes the physical backing charged at admission.
        Switch("DARKBLOOM_QWEN4_PAGED_SEGMENT_MIB", .exactly("64"), capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MULTIROW_BANK", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_DENSE", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_LAYER_ASYNC", .zero),
        Switch("DARKBLOOM_QWEN4_ROUTER_WIDE", .offWord),
        Switch("DARKBLOOM_QWEN4_QMV_INTERLEAVE", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_ROW_BATCH", .offWord),
        Switch("DARKBLOOM_CBV2_PAGED_SHARED_ROW_TRANSFERS", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_GDN_STEP", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_MOE_FOLDS", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_QSA_FOLDS", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_QMV_GROUPED", .offWord),
        Switch("DARKBLOOM_QWEN4_INDEX_ROW_BATCH", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_ROUTER_GEMV", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_MOE_ROUTER_LAUNCH", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_MOE_ROWS_ADJACENT", .offWord),
        Switch("DARKBLOOM_QWEN4_MULTIROW_QMV_MULTI_TOKEN", .offWord),
        Switch("DARKBLOOM_QWEN4_HEAD_MULTIROW", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_ROW_STATES", .offWord),
        // Two to four rows read their recurrent states in place; `0` copies each before every step.
        Switch("DARKBLOOM_QWEN4_GDN_STATES_IN_PLACE", .offWord),
        Switch("DARKBLOOM_CBV2_PAGED_ROWS_SDPA", .offWord),
        // MTP.
        Switch("DARKBLOOM_QWEN4_MTP_COHORTS", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_MTP_ROW_WIDTHS", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_MTP_COHORT_DRAFTS", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_ORDINARY_HISTORY", .offWord),
        // On for an M5 Ultra only: requests with images draft from their first answer token, in groups
        // too. `0` keeps them, and any beside one, plain.
        Switch("DARKBLOOM_QWEN4_MTP_IMAGE_REQUESTS", .offWord, onByDefault: false),
        // On for an M5 Ultra only: rows with their own positions share the multirow path of text rows.
        Switch("DARKBLOOM_QWEN4_MULTIROW_POSITIONS", .offWord, onByDefault: false),
        // `1` keeps a request with images from drafting while another request runs.
        Switch("DARKBLOOM_QWEN4_MTP_IMAGE_ALONE", .onWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_CB_OPS", .zero),
        Switch("DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_CAP", .offWord),
        // Read by the provider (`SDKFeatureDefaults.applyMTPDefaults`), not the
        // SDK: Qwen4-35B-A3B's grammar-aware MTP. Unset and `1` are both on for
        // A3B and reach no other model; `0` keeps its constrained rows target-only.
        Switch(SDKFeatureDefaults.qwen4GrammarMTPKey, .offWord),
        // Read by the provider (`SDKFeatureDefaults.applyMTPDefaults`), not the
        // SDK: Qwen4-35B-A3B's stop-string MTP rows. Unset and `1` are both on
        // for A3B and reach no other model; `0` keeps its stop-string rows target-only.
        Switch(SDKFeatureDefaults.qwen4StopStringMTPKey, .offWord),
        // Read by the provider (`Qwen4ToolArgumentChecks`), not the SDK: a Qwen4-35B-A3B
        // request's tool-call checks assert `format` and a non-literal `pattern`;
        // `0` keeps Qwen4 on the two global switches, as in 0.10.24.
        Switch("DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS", .offWord),
        // SDK-read (MTP's cohort rule, ca7ba4f3): under grammar-aware MTP a grammar-verified row drafts
        // only while it is the one decode row; `0` lets it draft in a cohort too. The M5 Ultra's
        // profile sets `0`, so `1` must reach the service too, beside the off words it always took.
        Switch("DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE", .oneOf(["1", "0", "false", "no", "off"]), onByDefault: false),
        // Every drafter's cold-outlier cost refresh (depth policy; tokens unchanged).
        Switch("DARKBLOOM_CBV2_MTP_COLD_REFRESH", .offWord),
        // Whether a cohort drafts: priced against chained plain steps.
        Switch("DARKBLOOM_QWEN4_MTP_CHAINED_BASELINE", .offWord, capacity: true),
        Switch("DARKBLOOM_CBV2_MTP_CHAINED_PROBE", .offWord, capacity: true),
        // Depth policy: `1` brings back the earlier rule for every Qwen4 target.
        Switch("DARKBLOOM_QWEN4_MTP_D3_BUMP", .onWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_COPY_ROUNDS_AS_SAMPLES", .onWord, onByDefault: false),
        // MTP per-model defaults: `0` gives every target Flash-Next's earlier path.
        Switch("DARKBLOOM_QWEN4_MTP_CONTEXT_COPY", .zero, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_COST_REFRESH", .zero, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_PRIME_TOKENS", .zero, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_ALL", .zero, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_PREFOLD", .offWord, onByDefault: false),
        // Decode and verify kernels.
        Switch("DARKBLOOM_QWEN4_DECODE_CB_OPS", .zero),
        Switch("DARKBLOOM_QWEN4_ROW_OWNED_ROUTER", .offWord),
        Switch("DARKBLOOM_QWEN4_FUSED_ROUTER", .offWord),
        Switch("DARKBLOOM_QWEN4_ROUTER_GEMV", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_DECODE_FOLDS", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_FOLD_FRONT", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_FOLD_COMBINE", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_FOLD_TAIL", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_FOLD_ROUTED", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_FOLD_ROUTER", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_FRONT_SPLIT", .zero),
        Switch("DARKBLOOM_QWEN4_MOE_TAIL_PARALLEL", .zero),
        Switch("DARKBLOOM_QWEN4_SHARED_SWIGLU", .offWord),
        Switch("DARKBLOOM_QWEN4_COMPILED_MOE", .offWord),
        Switch("DARKBLOOM_QWEN4_COMPILED_GDN", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_FUSED_CONV", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_FUSED_QK", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_FUSED_NORM", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_FUSED_GATES", .zero),
        Switch("DARKBLOOM_QWEN4_GDN_FUSED_STEP", .zero),
        Switch("DARKBLOOM_QWEN4_GDN_FUSED_VERIFY", .zero),
        Switch("DARKBLOOM_QWEN4_RMSNORM_KERNEL", .zero),
        Switch("DARKBLOOM_QWEN4_QSA_QK_KERNEL", .zero),
        Switch("DARKBLOOM_QWEN4_INDEX_QUERY_KERNEL", .zero),
        Switch("DARKBLOOM_QWEN4_QSA_PROJECTION_FOLD", .zero),
        Switch("DARKBLOOM_QWEN4_VERIFY_CAUSAL_SDPA", .offWord),
        Switch("DARKBLOOM_QWEN4_QMV_KSPLIT", .zero),
        Switch("DARKBLOOM_QWEN4_QMV_TOKEN_MINOR", .offWord),
        Switch("DARKBLOOM_QWEN4_QMV_TOKEN_GROUPED", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_FUSED", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_TWO_LAUNCH", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_TOKEN_GROUPED", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_FUSE_RESIDUAL", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_WIDE_SPLIT", .zero),
        // `16` restores the 16-way split for every call; `32` is an opt-in.
        Switch("DARKBLOOM_QWEN4_HC_SPLIT", .exactly("16"), onByDefault: false),
        Switch("DARKBLOOM_QWEN4_EXACT_SHARED_GATE", .zero),
        Switch("DARKBLOOM_QWEN4_QMV_MULTI_GROUPED", .offWord),
        Switch("DARKBLOOM_QWEN4_QMV_SPLIT_WINDOW", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_TAIL_LANE_COMBINE", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_FRONT_EARLY_RANKS", .offWord),
        // Shared Qwen 3.5 GDN code: `1` gives Qwen4 the parameter-tree walk again.
        Switch("DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK", .onWord, onByDefault: false),
        // Prefill.
        Switch("DARKBLOOM_QWEN4_HC_PREFILL", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_PREFILL_NAX", .offWord),
        // The last layer reads the prompt rows the drafter keeps; off runs every row.
        Switch("DARKBLOOM_QWEN4_LAST_LAYER_HISTORY_TAIL", .offWord),
        // On for an M5 Ultra only: fused prompt launches at every width of a prompt block, not only 512 rows.
        Switch("DARKBLOOM_QWEN4_HC_PREFILL_DOWN_WIDE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_SHARED_GATE_UP_WIDE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_GDN_WIDE_GATED_NORM", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_NAX", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_INDEXER_NAX", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_PIPELINED", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_PREFILL_STRIDED_KV", .offWord),
        Switch("DARKBLOOM_QWEN4_PREFILL_MIRROR", .zero, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_GDN_PACKED", .offWord),
        // Inverted polarity: exactly `1` brings back A3B's expert tiles.
        Switch("DARKBLOOM_QWEN4_A3B_PREFILL_TILES", .exactly("1"), onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MOE_PREFILL", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_PREFILL_FOLD", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_ONE_WARP", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_KEY_MAJOR", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL_PREFILL", .offWord),
        Switch("DARKBLOOM_QWEN4_PREFILL_MIRROR_GROW", .offWord),
        // The serving scheduler widens Qwen4 prompt steps only while it is on.
        Switch("DARKBLOOM_QWEN4_WIDE_PREFILL", .offWord, capacity: true),
        // N-gram table and logits.
        Switch("DARKBLOOM_QWEN4_PLE_GPU_GATHER", .offWord),
        Switch("DARKBLOOM_QWEN4_PLE_MADVISE", .offWord),
        Switch("DARKBLOOM_QWEN4_RESERVED_TOKEN_MASK", .offWord),
        Switch("DARKBLOOM_RESPONSES_TEXT_FORMAT", .offWord),
        // Added on 2026-12-07 from the SDK's kill-switch page (integration 2ea7c1f7): its behaviour
        // switches the list lacked. Diagnostics, profilers, lab arms and tuning numbers stay out.
        // On by default on the A3B path.
        Switch("DARKBLOOM_QWEN4_MULTIROW_QMV_SPLIT_WINDOW", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_PAGED_SELECTED", .offWord),
        Switch("DARKBLOOM_QWEN4_PAGED_SELECTED_GATHER_BOUND", .zero),
        Switch("DARKBLOOM_QWEN4_QSA_PARALLEL_SCORES", .zero),
        Switch("DARKBLOOM_QWEN4_QSA_PARALLEL_FULL_KV", .zero),
        // SDK default is `5` for both Qwen4-35B-A3B (`qwen4_moe`) and Flash-Next.
        // Forward `4` (0.10.25 c4-off cap), `5` (explicit SDK default), and `2` (0.10.26 solo-only rollback).
        Switch("DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS", .oneOf(["4", "5", "2"]), capacity: true, onByDefault: false),
        // The Flash-Next stack's earlier kernels, which also run the A3B path.
        Switch("DARKBLOOM_QWEN4_AFFINE_QMM", .offWord),
        Switch("DARKBLOOM_QWEN4_AFFINE_INJECT_PAD", .offWord),
        Switch("DARKBLOOM_QWEN4_AFFINE_QMV", .offWord),
        Switch("DARKBLOOM_QWEN4_GATHER_QMM", .offWord),
        Switch("DARKBLOOM_QWEN4_BF16_HIDDEN", .offWord),
        Switch("DARKBLOOM_QWEN4_FUSE_ELEMENTWISE", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_BLOCKED", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_STACKED_VERIFY", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_COMPILE", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_HYBRID", .offWord),
        Switch("DARKBLOOM_QWEN4_NATIVE_QSA", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_INDEXER", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_TOPK", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_STEEL", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_INDEX_CAPACITY", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_VERIFY_GATHER", .offWord),
        Switch("DARKBLOOM_QWEN4_PLE_DEFERRED", .offWord),
        Switch("DARKBLOOM_QWEN4_PLE_GATHER", .offWord),
        Switch("DARKBLOOM_QWEN4_WEIGHTED_UNSORT", .offWord),
        Switch("DARKBLOOM_QWEN4_EXACT_HEAD", .zero),
        Switch("DARKBLOOM_QWEN4_LAYER_ASYNC", .zero),
        // Per-model defaults: on for Qwen4-35B-A3B; an on word reaches every Qwen4 target.
        Switch("DARKBLOOM_QWEN4_GDN_VEC_STATE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_POOLED_INCREMENTAL", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_EARLY_DRAFTS", .zero, onByDefault: false),
        // Opt-ins today: only their off value is forwarded, so a later default keeps a rollback.
        Switch("DARKBLOOM_QWEN4_HC_RPT8", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH", .zero, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_CPU_PRERAMP", .zero, onByDefault: false),
        // Added with the SDK lane merges since 2026-12-04, on for Qwen4-35B-A3B.
        Switch("DARKBLOOM_QWEN4_QSA_DECODE_SELECTOR", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_SELECTOR_V2", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_SCORE_BALANCE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_GATHER_V2", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MIRROR_BOUNDED", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_INDEX_CAPACITY_V2", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_FUSED_GATHER", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_DECODE_CORE", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_DECODE_QK", .offWord),
        Switch("DARKBLOOM_QWEN4_QMV_TILE", .offWord),
        Switch("DARKBLOOM_QWEN4_HEAD_TILE", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_TILE", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_COMPACT_VERIFY", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_WINDOW_ROWS_ADJACENT", .offWord),
        Switch("DARKBLOOM_QWEN4_RMSNORM_SG", .offWord),
        Switch("DARKBLOOM_QWEN4_PLE_ID_KERNEL", .offWord),
        Switch("DARKBLOOM_QWEN4_GREEDY_PICK", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_HISTORY_COMPACT", .offWord),
        Switch("DARKBLOOM_QWEN4_MIXED_DENSE_ROWS", .offWord),
        Switch("DARKBLOOM_QWEN4_HC_ACT_ONCE", .offWord),
        Switch("DARKBLOOM_QWEN4_GATHER_CAPACITY", .offWord),
        Switch("DARKBLOOM_QWEN4_PREFILL_MIRROR_KEEP", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_NAX_GATEUP", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_NAX_ROWMAP", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_NAX_SWIGLU", .offWord),
        Switch("DARKBLOOM_QWEN4_MOE_NAX_DOWN", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_INDEXER_STAGED", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_TOPK_COMPACT", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_PREFILL_MODULE", .offWord),
        Switch("DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT", .offWord),
        Switch("DARKBLOOM_QWEN4_GDN_PREFILL_PREWORK", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_GRAMMAR_PAIR", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_STEP_COMPACT", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_STEP_HISTORY_STORAGE", .offWord),
        Switch("DARKBLOOM_QWEN4_SAMPLER_FUSED", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_TOPK_FIRST_DRAW", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_MIRROR_RELEASE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_HC_FOLD", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QMV_NARROW_TILE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_SPARSE_ROWS_BATCH", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_SPARSE_ROWS_SELECT_BATCH", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_DENSE_DECODE_READ", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_DENSE_ROWS_READ", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_ASYNC_INDEXER_RELEASE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_LAYER_SUBMIT", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_IDLE_WAKE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_IDLE_WAKE_LONG_BACKOFF", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_IDLE_WAKE_COALESCE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_SCORE_TILE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_GATHER_SCRATCH", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_GATHER_VIEWS", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_STATE_TIE", .offWord, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_STATE_SPECS", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_MTP_DECLARE_NATIVE", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_MTP_BACKLOG_MIRROR_COUPLED", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_QSA_DECLARE_NATIVE", .offWord, capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_QSA_DECLARE_TIGHT", .offWord, capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_MIRROR_CHARGED", .offWord, capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_PREFILL_MIRROR_NEEDS_ADMISSION", .offWord, capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MTP_BACKLOG_TIGHT", .offWord, capacity: true, onByDefault: false),
        // Added in 0.10.25, provider-side: a Qwen4-35B-A3B request with a small output
        // limit and no thinking control renders the no-thinking prompt; an off word keeps
        // the model's default thinking (`Qwen4SmallLimitThinkingDefault`).
        Switch("DARKBLOOM_QWEN4_SMALL_LIMIT_THINKING_OFF", .offWord),
        // Added in 0.10.25, provider-side: a Qwen4-35B-A3B `auto` tool call is checked before the
        // response starts, and a refused one is served once more on this Mac; an off word returns
        // every call as generated, as in 0.10.24 (`Qwen4AutoCallCheck`, `Qwen4AutoCallRetry`).
        Switch("DARKBLOOM_QWEN4_AUTO_CALL_CHECK", .offWord),
        Switch("DARKBLOOM_QWEN4_AUTO_CALL_RETRY", .offWord),
        // Added in 0.11.2, provider-side: an `auto` call streams while it is generated when the call
        // grammar holds its tool to the whole declared schema; an off word holds every Qwen4 call
        // until it is complete and checked, as in 0.11.0 (`Qwen4StreamedCallCoverage`).
        Switch("DARKBLOOM_QWEN4_STREAM_TOOL_CALLS", .offWord),
        // SDK-read (`Qwen4ExpTextModel.prepareConcurrentMTPKernels`): load-time
        // pre-warming of bounded Qwen4-35B-A3B MTP and multirow Metal kernels;
        // `0` restores lazy first-use compilation.
        Switch("DARKBLOOM_QWEN4_PREPARE_MTP_KERNELS", .offWord),
    ]

    static let byKey: [String: Switch] = Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })

    /// The switches `environment` throws, with the values it throws them to,
    /// for the service plist. Only restores and bounded storage overrides pass.
    public static func passthrough(from environment: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for entry in all {
            guard let value = environment[entry.key] else { continue }
            // Overrides are not restores: they still drop a reviewed serving profile.
            switch entry.key {
            case "DARKBLOOM_QWEN4_RETAIN_SEGMENT_MIB":
                if let mib = Int(value), (0...512).contains(mib), String(mib) == value { out[entry.key] = value }
            case "DARKBLOOM_CBV2_AUX_VM_PAGES", "DARKBLOOM_CBV2_LEAF_FIRST",
                 "DARKBLOOM_CBV2_MANIFEST_BOUNDS", "DARKBLOOM_CBV2_RETAIN_CACHED_PREFIX":
                if value == "0" || value == "1" { out[entry.key] = value }
            default:
                if entry.restores(value) { out[entry.key] = value }
            }
        }
        return out
    }

    /// Whether `key = value` leaves a reviewed serving profile valid: a listed
    /// switch that does not change capacity, at a restoring value or (for an
    /// on-by-default switch) its default `1`.
    static func keepsServingProfile(key: String, value: String) -> Bool {
        guard let entry = byKey[key], !entry.changesCapacity else { return false }
        return entry.restores(value) || (entry.onByDefault && value == "1")
    }
}
