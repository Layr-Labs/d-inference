// Copyright © 2026 Eigen Labs.
import Foundation

/// The reviewed native Qwen4 kill switches an installed service carries.
///
/// The SDK reads each of these once per process (one, `DARKBLOOM_QWEN4_MTP_GRAMMAR`,
/// the provider reads when it builds an engine). Unset, the Qwen4-35B-A3B
/// fast path runs; the listed value restores the earlier path (`0` for most;
/// `1` for the few whose new behaviour is a removal, `Restore.onWord`). An installed
/// service sees only what its plist forwards, so `LaunchAgent.passthroughEnvironment`
/// forwards these switches, and only with a restoring value (`restores`):
/// a value that turns something on, a diagnostic (token-logging round logs,
/// profilers), a non-exact opt-in (tensor-unit QSA) and a test-only key are
/// never written into the plist.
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
        /// Exactly `0`: the SDK compares the raw value.
        case zero
        /// `0`, `false`, `no` or `off`, trimmed and in any case.
        case offWord
        /// `1`, `true`, `yes` or `on`, trimmed and in any case: the switch
        /// brings back what the new path removed.
        case onWord
        /// Exactly this string, as the SDK compares it (`1` for an
        /// inverted-polarity switch, `16` for a width).
        case exactly(String)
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
        public var restoringValue: String {
            switch restore {
            case .zero, .offWord: "0"
            case .onWord: "1"
            case .exactly(let value): value
            }
        }

        /// Whether `value` restores the earlier path.
        public func restores(_ value: String) -> Bool {
            switch restore {
            case .zero: value == "0"
            case .exactly(let restoring): value == restoring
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
        // Exact multirow and batching.
        Switch("DARKBLOOM_QWEN4_BATCHED_QSA", .zero, capacity: true, onByDefault: false),
        Switch("DARKBLOOM_QWEN4_MULTIROW", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL", .offWord, capacity: true),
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
        Switch("DARKBLOOM_CBV2_PAGED_ROWS_SDPA", .offWord),
        // MTP.
        Switch("DARKBLOOM_QWEN4_MTP_COHORTS", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_MTP_ROW_WIDTHS", .offWord, capacity: true),
        Switch("DARKBLOOM_QWEN4_MTP_COHORT_DRAFTS", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_ORDINARY_HISTORY", .offWord),
        Switch("DARKBLOOM_QWEN4_MTP_CB_OPS", .zero),
        Switch("DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_CAP", .offWord),
        // Read by the provider (`SDKFeatureDefaults.applyMTPDefaults`), not the
        // SDK: Qwen4-35B-A3B's grammar-aware MTP. Unset and `1` are both on for
        // A3B and reach no other model; `0` keeps its constrained rows target-only.
        Switch(SDKFeatureDefaults.qwen4GrammarMTPKey, .offWord),
        // SDK-read (MTP's cohort rule, ca7ba4f3): under grammar-aware MTP a grammar-verified row drafts
        // only while it is the one decode row; `0` lets it draft in a cohort too.
        Switch("DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE", .offWord),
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
    ]

    static let byKey: [String: Switch] = Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })

    /// The switches `environment` throws, with the values it throws them to,
    /// for the service plist. Unlisted keys and values that do not restore
    /// are left out.
    public static func passthrough(from environment: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for entry in all {
            if let value = environment[entry.key], entry.restores(value) { out[entry.key] = value }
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
