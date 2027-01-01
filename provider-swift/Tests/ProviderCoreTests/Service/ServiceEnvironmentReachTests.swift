import Foundation
import Testing
@testable import ProviderCore

/// launchd does not inherit the installing shell, so a `DARKBLOOM_*` key the
/// sources read reaches an installed service only through
/// `LaunchAgent.passthroughEnvKeys`. A key in no list works in a foreground
/// run and is silently unset in the service. These tests read the sources:
/// every key is declared once, as forwarded or as not forwarded with a reason
/// (`LaunchAgent.unforwardedEnvKeyGroups`), and no declaration outlives its key.
@Suite struct ServiceEnvironmentReachTests {
    // MARK: - The scan

    /// The `"DARKBLOOM_..."` string literals of `provider-swift/Sources`.
    /// `libs/` is not read: the SDK declares its own names there.
    struct Literals {
        /// A complete key, with the files that spell it.
        var keys: [String: Set<String>] = [:]
        /// A literal keys are built from: it ends in an interpolation, or in
        /// `_` anywhere but as the argument of `hasPrefix(`.
        var builtPrefixes: Set<String> = []
        /// A literal ending in `_` that is the argument of `hasPrefix(`: it
        /// selects a family from an environment and builds no key.
        var filterPrefixes: Set<String> = []
        /// A literal that starts with a key and goes on with other text.
        var unclassified: [String] = []
        var files: Set<String> = []

        /// The keys spelled in any file but `excluded`.
        func keys(outside excluded: Set<String>) -> Set<String> {
            Set(keys.filter { !$0.value.isSubset(of: excluded) }.keys)
        }

        /// An opening quote and the name after it. Held here so one scan
        /// compiles it once, not once a file.
        private let literal = #/"(DARKBLOOM_[A-Z0-9_]*)/#

        /// Sorts each `"DARKBLOOM_..."` literal of one source file's text
        /// into the sets above.
        mutating func add(source text: String, file: String) {
            for match in text.matches(of: literal) {
                let name = String(match.output.1)
                let rest = text[match.range.upperBound...]
                if rest.hasPrefix("\\(") {
                    builtPrefixes.insert(name)
                } else if !rest.hasPrefix("\"") {
                    unclassified.append("\(file): \"\(name)\(rest.prefix(24))")
                } else if !name.hasSuffix("_") {
                    keys[name, default: []].insert(file)
                } else if text[..<match.range.lowerBound].hasSuffix("hasPrefix(") {
                    filterPrefixes.insert(name)
                } else {
                    builtPrefixes.insert(name)
                }
            }
        }
    }

    static let registryFile = "ProviderCore/Service/LaunchAgent+UnforwardedEnvironment.swift"
    static let forwardListFile = "ProviderCore/Service/LaunchAgentForwardingRegistry.swift"

    /// The registry spells the keys it declares, or names the `DeveloperSwitch`
    /// that does, so it is never a reader. `visit` sees every source file's
    /// path and text, the registry's too: a suite that checks something else
    /// of the same sources reads them here.
    static func scan(visiting visit: (_ file: String, _ source: String) -> Void = { _, _ in }) throws -> Literals {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
            .standardizedFileURL
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var found = Literals()
        for case let url as URL in files where url.pathExtension == "swift" {
            let file = String(url.standardizedFileURL.path.dropFirst(sources.path.count + 1))
            found.files.insert(file)
            let source = try String(contentsOf: url, encoding: .utf8)
            visit(file, source)
            guard file != registryFile else { continue }
            found.add(source: source, file: file)
        }
        return found
    }

    // MARK: - The audit

    /// What is wrong between the keys the sources spell and the declarations.
    struct Audit: Equatable {
        /// Read in the sources, in neither list.
        var undeclared: [String] = []
        /// Declared more than once: in both lists, twice in one, or beside a
        /// prefix that already covers it.
        var declaredTwice: [String] = []
        /// Declared, and no source outside the two lists spells it any more.
        var stale: [String] = []
        /// Forwarded, and no provider source outside the forward list reads it.
        var forwardedWithoutReader: [String] = []
        /// A prefix keys are built from that is not a declared key family, or
        /// a filter's prefix that is neither one nor a known family filter.
        var undeclaredPrefixes: [String] = []
    }

    static func audit(
        spelled: Set<String>, read: Set<String>, builtPrefixes: Set<String>, filterPrefixes: Set<String>,
        forwarded: Set<String>, unforwarded: [String], unforwardedPrefixes: Set<String>
    ) -> Audit {
        let declared = Set(unforwarded)
        func covered(_ key: String) -> Bool { unforwardedPrefixes.contains { key.hasPrefix($0) } }
        var audit = Audit()
        audit.undeclared = spelled.filter {
            !forwarded.contains($0) && !declared.contains($0) && !covered($0) && !notEnvironmentKeys.contains($0)
        }.sorted()
        let repeated = Dictionary(grouping: unforwarded, by: { $0 }).filter { $0.value.count > 1 }.keys
        audit.declaredTwice = Set(repeated).union(declared.intersection(forwarded))
            .union(declared.union(forwarded).filter(covered))
            .union(declared.union(forwarded).intersection(notEnvironmentKeys)).sorted()
        audit.stale = declared.subtracting(read)
            .union(unforwardedPrefixes.subtracting(builtPrefixes).subtracting(filterPrefixes))
            .union(notEnvironmentKeys.subtracting(spelled)).union(familyFilters.subtracting(filterPrefixes)).sorted()
        audit.forwardedWithoutReader = forwarded.subtracting(read).sorted()
        // `familyFilters` excuses a filter only: a prefix that builds keys is a family to declare.
        audit.undeclaredPrefixes = builtPrefixes.subtracting(unforwardedPrefixes)
            .union(filterPrefixes.subtracting(unforwardedPrefixes).subtracting(familyFilters)).sorted()
        return audit
    }

    static func audit(_ literals: Literals, forwarded: Set<String> = LaunchAgent.forwardedEnvKeys) -> Audit {
        audit(spelled: Set(literals.keys.keys), read: literals.keys(outside: [forwardListFile]),
              builtPrefixes: literals.builtPrefixes, filterPrefixes: literals.filterPrefixes, forwarded: forwarded,
              unforwarded: LaunchAgent.unforwardedEnvKeyGroups.flatMap(\.keys),
              unforwardedPrefixes: Set(LaunchAgent.unforwardedEnvKeyPrefixes.keys))
    }

    // MARK: - What the scan cannot decide by itself

    /// A heredoc delimiter in a printed shell command
    /// (`ClusterLinkIsolationPlan.manualDelimiter`), and the switch matrix's
    /// family filters that take the families after them (`DARKBLOOM_INKLING2_`,
    /// `DARKBLOOM_QWEN35_`; `ProviderSwitchActivationMatrix.family(of:)`): not
    /// variables.
    static let notEnvironmentKeys: Set<String> = ["DARKBLOOM_CLUSTER_LINK", "DARKBLOOM_INKLING", "DARKBLOOM_QWEN"]

    /// Prefixes the sources filter an environment by (`hasPrefix`: the
    /// checkpoint identity, the calibration launch, the deadline and
    /// performance profiles, the switch schema and activation matrix). An
    /// entry excuses the filter, never a key built from the same prefix.
    static let familyFilters: Set<String> = [
        "DARKBLOOM_", "DARKBLOOM_CBV2_", "DARKBLOOM_CLUSTER_", "DARKBLOOM_DIFFUSION_", "DARKBLOOM_GEMMA4_",
        "DARKBLOOM_GEMMA_", "DARKBLOOM_GPTOSS_", "DARKBLOOM_MIMO_", "DARKBLOOM_MTP_", "DARKBLOOM_NEMOTRON35_",
        "DARKBLOOM_PREFIX_", "DARKBLOOM_QWEN36_DEMANDED_", "DARKBLOOM_QWEN4_", "DARKBLOOM_QWEN_",
    ]

    /// Forwarded keys no provider source reads. The SDK under `libs/` or MLX
    /// reads them, which this scan does not cover, so a retired one is not
    /// caught here. `DARKBLOOM_MLX_RESOURCE_DEBUG` has no reader in this
    /// repository or its submodules; it stays because the forward list must
    /// not change without a maintainer's decision. The reader of
    /// `DARKBLOOM_CBV2_PREP_HOLD_DEFER_TO_TAIL_ALIGN` is mlx-swift-lm 1e58eb0e;
    /// of `DARKBLOOM_GEMMA_HELD_START_AT_LIMIT_TEXT`, mlx-swift-lm 8d47fec0
    /// (`GemmaHeldStartAtLimit`, step 3g).
    static let forwardedForTheSDK: Set<String> = [
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR", "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_CACHE_HIGH_MB",
        "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_COOLDOWN_MS", "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR_RESOURCE_HIGH_PERCENT",
        "DARKBLOOM_CBV2_ARRIVAL_ORDER_FIRST_TURNS", "DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM",
        "DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST", "DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST_BREATH_MS",
        "DARKBLOOM_CBV2_SHORT_ANSWERS_FIRST_JOB_SHARE",
        "DARKBLOOM_INKLING2_DSPARK_BOUNDED_ROWS",
        "DARKBLOOM_CBV2_CHAIN_PAST_DEFERRED_WAITERS", "DARKBLOOM_CBV2_DEADLINE_RETIRED_INFLIGHT",
        "DARKBLOOM_CBV2_DECODE_FIXED_COST", "DARKBLOOM_CBV2_DECODE_PRIORITY", "DARKBLOOM_CBV2_DECODE_ROW_COST",
        "DARKBLOOM_CBV2_ENGINE_PROFILE", "DARKBLOOM_CBV2_FAIR_SHARE_CONTEXT_NS", "DARKBLOOM_CBV2_FAIR_SHARE_DECODE",
        "DARKBLOOM_CBV2_FAIR_SHARE_DECODE_FIXED_US", "DARKBLOOM_CBV2_FAIR_SHARE_DECODE_ROW_US",
        "DARKBLOOM_CBV2_FAIR_SHARE_DRAFT_DEPTH", "DARKBLOOM_CBV2_FAIR_SHARE_MAX_STALL_ROUNDS",
        "DARKBLOOM_CBV2_FAIR_SHARE_MIN_TOKENS", "DARKBLOOM_CBV2_FAIR_SHARE_PREFILL_TOKEN_US",
        "DARKBLOOM_CBV2_FAIR_SHARE_SHORT_GRACE_US", "DARKBLOOM_CBV2_FAIR_SHARE_SLICE_OVERHEAD_US",
        "DARKBLOOM_CBV2_FAIR_SHARE_TARGET_ROUND_US", "DARKBLOOM_CBV2_FINISHING_LANE_MAX_TOKENS",
        "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID", "DARKBLOOM_CBV2_HYBRID_PREFIX_DEDUP",
        "DARKBLOOM_CBV2_HYBRID_RADIX_SYNTHESIS", "DARKBLOOM_CBV2_IDLE_ALLOCATOR_CACHE_TRIM",
        "DARKBLOOM_CBV2_IDLE_WAKE", "DARKBLOOM_CBV2_IDLE_WAKE_COALESCE", "DARKBLOOM_CBV2_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL", "DARKBLOOM_CBV2_MTP_BATCH_DEPTH",
        "DARKBLOOM_CBV2_MTP_CERTIFIED_VERIFY", "DARKBLOOM_CBV2_MTP_EARLY_DRAFTS",
        "DARKBLOOM_CBV2_MTP_MIXED_CARRY_ROUNDS", "DARKBLOOM_CBV2_MTP_POST_VERIFY_SPEC",
        "DARKBLOOM_CBV2_MTP_WIDTH_LEARNING", "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP",
        "DARKBLOOM_CBV2_PACKED_PREFILL_MIXED_SAMPLE", "DARKBLOOM_CBV2_PAGED_ALLOCATOR_V2",
        "DARKBLOOM_CBV2_PAGED_LAST_QUERY", "DARKBLOOM_CBV2_PAGED_ROWS_SDPA_PARTITION",
        "DARKBLOOM_CBV2_PAGED_SEGMENT_BINDING_CACHE", "DARKBLOOM_CBV2_PREFILL_COMPLETION_PUBLISH",
        "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET", "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS",
        "DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS", "DARKBLOOM_CBV2_PREFILL_TOKEN_COST",
        "DARKBLOOM_CBV2_PREP_HOLD_DEFER_TO_TAIL_ALIGN", "DARKBLOOM_CBV2_PREP_HOLD_MAX_MS",
        "DARKBLOOM_CBV2_STRIDED_SEGMENT_WRITE", "DARKBLOOM_CBV2_WARM_FINISHING_CLAIM",
        "DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED", "DARKBLOOM_CONSTRAINT_SPAN_BUDGET",
        "DARKBLOOM_DEEPSEEK_INDEXER_NAX",
        "DARKBLOOM_DEEPSEEK_V4_SINK_FLAG_CACHE", "DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_MAX_ROWS", "DARKBLOOM_GEMMA4_FUSED_QKV",
        "DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION", "DARKBLOOM_GEMMA4_MTP_COLUMNS_AS_ROWS",
        "DARKBLOOM_GEMMA4_MTP_DRAFTER_FUSED", "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY", "DARKBLOOM_GEMMA4_MULTIROW_QMV",
        "DARKBLOOM_GEMMA4_PREFILL_LAST_QUERY", "DARKBLOOM_GEMMA4_RECT_ATTENTION",
        "DARKBLOOM_GEMMA4_VISION_POS_GATHER", "DARKBLOOM_GEMMA_VISION_FAST_PATH", "DARKBLOOM_GEMMA_HELD_START_AT_LIMIT_TEXT",
        "DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16",
        "DARKBLOOM_GLM5NEXT_DECODE_CB_OPS", "DARKBLOOM_GLM5NEXT_MTP_CB_OPS",
        "DARKBLOOM_GLM5NEXT_PARALLEL_LOAD_CHECKS", "DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING",
        "DARKBLOOM_INKLING2_CERTIFIED_VERIFY", "DARKBLOOM_INKLING2_DECODE_CB_OPS",
        "DARKBLOOM_INKLING2_DEC_BITREV", "DARKBLOOM_INKLING2_EXPERT_WTILE_DOWN", "DARKBLOOM_INKLING2_EXPERT_WTILE_UP",
        "DARKBLOOM_INKLING2_LOSSLESS_CODEC", "DARKBLOOM_INKLING2_MX_PLANE", "DARKBLOOM_INKLING2_PACKED_TILES_ONLY",
        "DARKBLOOM_INKLING2_PREFILL_UNEMBED",
        "DARKBLOOM_INKLING2_DSPARK_POST_VERIFY_SPEC", "DARKBLOOM_INKLING2_GATE_FEW", "DARKBLOOM_INKLING2_MTP_CB_MB",
        "DARKBLOOM_INKLING2_MTP_MAX_DRAFT",
        "DARKBLOOM_INKLING2_POST_VERIFY_OVERLAP", "DARKBLOOM_INKLING2_PREFILL_CB_OPS",
        "DARKBLOOM_INKLING2_PREFILL_EARLY_FIRST", "DARKBLOOM_INKLING2_PREFILL_EARLY_STRIDE",
        "DARKBLOOM_MIMO_DECODE_EXPERTS",
        "DARKBLOOM_MIMO_DECODE_ROUTER_GEMV", "DARKBLOOM_MIMO_FUSED_DECODE_NORMS",
        "DARKBLOOM_MIMO_RECTANGULAR_SCALAR_DENSE", "DARKBLOOM_MIMO_ROW_EXACT_PROJECTION",
        "DARKBLOOM_MIMO_V26_DECODE_CB_OPS", "DARKBLOOM_MIMO_V26_MTP_CB_OPS", "DARKBLOOM_MLX_RESOURCE_DEBUG",
        "DARKBLOOM_MULTI_MODEL_SPECULATIVE_DRAFTS", "DARKBLOOM_MUSE_GLIMMER_DECODE_CB_OPS",
        "DARKBLOOM_MUSE_GLIMMER_MTP_CB_OPS", "DARKBLOOM_NATIVE_SEGMENT_RELEASE",
        "DARKBLOOM_PREFIX_CACHE_FAST_ROW_ENCODE", "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE",
        "DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS", "DARKBLOOM_PREFIX_RECURRENT_PROMPT_END",
        "DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT", "DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX", "DARKBLOOM_PREWARM_ALL",
        "DARKBLOOM_PREWARM_PROMPT_ROWS", "DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER",
        "DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS", "DARKBLOOM_QWEN35_VISION_FAST_PATH",
        "DARKBLOOM_QWEN3VL_FUSED_SDPA_72", "DARKBLOOM_QWEN4_B3_ADAPTIVE_TOPK", "DARKBLOOM_QWEN4_B3_EXPERT_DOWN",
        "DARKBLOOM_QWEN4_B3_EXPERT_REUSE", "DARKBLOOM_QWEN4_B3_GATEUP_REUSE", "DARKBLOOM_QWEN4_B3_GDN3",
        "DARKBLOOM_QWEN4_B3_LONG_TOPK", "DARKBLOOM_QWEN4_B3_RANK3", "DARKBLOOM_QWEN4_B3_SCORE3",
        "DARKBLOOM_QWEN4_CHECK_BATCH", "DARKBLOOM_QWEN4_DECODE_MOE_SB20", "DARKBLOOM_QWEN4_EXP_SHARED_PREPARE",
        "DARKBLOOM_QWEN4_GDN_DEFERRED_STATE",
        "DARKBLOOM_QWEN4_GDN_HALF_OUT_JOIN", "DARKBLOOM_QWEN4_GDN_HALF_OUT_V2",
        "DARKBLOOM_QWEN4_GDN_PREFILL_FGATES",
        "DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE", "DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE_V2",
        "DARKBLOOM_QWEN4_GDN_PREFILL_WINDOW", "DARKBLOOM_QWEN4_GDN_PREWORK_SLIDING",
        "DARKBLOOM_QWEN4_HC_FOLD3_WIDTH", "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6",
        "DARKBLOOM_QWEN4_JOIN_B3_PREFOLD",
        "DARKBLOOM_QWEN4_KERNEL_DISABLE", "DARKBLOOM_QWEN4_LAYER_SUBMIT_BATCH",
        "DARKBLOOM_QWEN4_KERNEL_CHOICE_TABLE", "DARKBLOOM_QWEN4_METAL_KERNEL_CACHE", "DARKBLOOM_QWEN4_MOE_COMBINE_VEC8",
        "DARKBLOOM_QWEN4_MOE_FLASHNEXT_FOLDS", "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128",
        "DARKBLOOM_QWEN4_MOE_PREFILL_GROUPED", "DARKBLOOM_QWEN4_MOE_PREFILL_ROW_ROUTER",
        "DARKBLOOM_QWEN4_MTP_ACCEPT3", "DARKBLOOM_QWEN4_MTP_B3_COLD_PREFOLD", "DARKBLOOM_QWEN4_MTP_B3_EARLY_MOE",
        "DARKBLOOM_QWEN4_MTP_B3_PARALLEL_IDS", "DARKBLOOM_QWEN4_MTP_B3_PLANE_HEAD",
        "DARKBLOOM_QWEN4_MTP_B3_PROJECT_ONE", "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET",
        "DARKBLOOM_QWEN4_MTP_COPY_HEAD_WAIT", "DARKBLOOM_QWEN4_MTP_HEAD6", "DARKBLOOM_QWEN4_MTP_LIST_IDS",
        "DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE", "DARKBLOOM_QWEN4_MTP_SECOND_DRAFT_FIRST",
        "DARKBLOOM_QWEN4_MTP_SKIP_PROMPT_REPLAY",
        "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND", "DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL", "DARKBLOOM_QWEN4_PFMOE",
        "DARKBLOOM_QWEN4_PFMOE_PANELS", "DARKBLOOM_QWEN4_PFMOE_ROUTER", "DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK",
        "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB", "DARKBLOOM_QWEN4_PLE_RESIDENCY", "DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD",
        "DARKBLOOM_QWEN4_PREFILL_DENSE_GDN_IN_TILES", "DARKBLOOM_QWEN4_PREFILL_DENSE_TALL",
        "DARKBLOOM_QWEN4_PREFILL_DENSE_V2", "DARKBLOOM_QWEN4_PREFILL_ROW_OWNED_ROUTE",
        "DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS", "DARKBLOOM_QWEN4_PREFILL_TAIL_ALIGN",
        "DARKBLOOM_QWEN4_QSA_BLOCK_BITMAP", "DARKBLOOM_QWEN4_QSA_DECODE_QK_DC32", "DARKBLOOM_QWEN4_QSA_FUSED_GATED",
        "DARKBLOOM_QWEN4_QSA_GATE_FUSED", "DARKBLOOM_QWEN4_QSA_GQA8_DEPAD", "DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE",
        "DARKBLOOM_QWEN4_QSA_INDEXER_NAX_SKIP_MASKED", "DARKBLOOM_QWEN4_QSA_PACKED_SCORE",
        "DARKBLOOM_QWEN4_QSA_POOLED_APPEND_EVAL", "DARKBLOOM_QWEN4_QSA_POOLED_BANK_KEEP",
        "DARKBLOOM_QWEN4_QSA_POOLED_BANK_TIGHT", "DARKBLOOM_QWEN4_QSA_POOLED_INPLACE",
        "DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY", "DARKBLOOM_QWEN4_QSA_SELECTOR_FORWARD",
        "DARKBLOOM_QWEN4_QSA_SELECT_REFRESH", "DARKBLOOM_QWEN4_QSA_SPARSE_SPLIT_VSTAGE",
        "DARKBLOOM_QWEN4_QSA_TOPK_COMPACT_DESC", "DARKBLOOM_QWEN4_QSA_TOPK_PARTITIONS",
        "DARKBLOOM_QWEN4_QSA_WIDE_GROUPS", "DARKBLOOM_QWEN4_ROUTER_PREFILL",
        "DARKBLOOM_QWEN4_SKIP_FINAL_SUFFIX_MIRROR",
        "DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION", "DARKBLOOM_QWEN_MTP_COHORT_DRAFTS", "DARKBLOOM_QWEN_MTP_MAX_BATCH",
        "DARKBLOOM_QWEN_MTP_ROW_WIDTHS", "DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN", "DARKBLOOM_QWEN_VALUE_CLOSE",
        "DARKBLOOM_RESIDUAL_RMS_NORM_M4", "DARKBLOOM_RESPONSES_INCOMPLETE_ITEM", "DARKBLOOM_STREAM_FAILURE_CLASS",
        "DARKBLOOM_TOOL_ARGUMENT_ORDER", "DARKBLOOM_TOOL_PARSER_FIXES", "DARKBLOOM_TTFT_GDN_BLOCKED",
        "MLXFAST_QWEN4_HC_PAIRS", "MLXFAST_QWEN4_HC_SHORT_HOST", "MLXFAST_QWEN4_HC_WINDOW",
        "MLXFAST_QWEN4_ROUTER_MT", "MLX_ENABLE_TF32", "MLX_GATHER_QMM_EXPERT_SLICES",
    ]

    /// The keys whose forwarding is an open maintainer decision
    /// (`UnforwardedReason.undecided`). This set only loses keys: a decided
    /// key moves to `passthroughEnvKeys` or to a real reason and leaves here.
    static let openDecisions: Set<String> = [
        "DARKBLOOM_ACTIVATION_RESERVE_GB", "DARKBLOOM_CBV2_LEGACY_REQUEST_TIMEOUT", "DARKBLOOM_CLUSTER_QUEUE_WAITING",
        "DARKBLOOM_CLUSTER_WARMUP", "DARKBLOOM_ENGINE_V2_VLM_PARITY_CHECK", "DARKBLOOM_EXPERIMENT_HASH_STREAM_FIRST",
        "DARKBLOOM_EXPERIMENT_HASH_WORKERS", "DARKBLOOM_MAX_IMAGE_MEGAPIXELS", "DARKBLOOM_MAX_MEDIA_MIB",
        "DARKBLOOM_MAX_REQUEST_IMAGE_MEGAPIXELS", "DARKBLOOM_MAX_REQUEST_VIDEO_FRAME_MEGAPIXELS",
        "DARKBLOOM_MAX_VIDEOS_PER_REQUEST", "DARKBLOOM_MAX_VIDEO_SECONDS", "DARKBLOOM_MEM_CAP_FRACTION",
        "DARKBLOOM_NO_UPDATE_CHECK", "DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS", "DARKBLOOM_TEMPLATE_JSON",
        "DARKBLOOM_TEMPLATE_JSON_LEGACY", "DARKBLOOM_VISION_MAX_TOWER_PATCHES",
    ]

    // MARK: - Tests

    @Test func everyKeyTheSourcesReadIsDeclaredOnce() throws {
        let literals = try Self.scan()
        #expect(literals.files.count > 100, "found only \(literals.files.count) source files")
        #expect(literals.files.isSuperset(of: [Self.registryFile, Self.forwardListFile]),
                "the two lists moved; update the paths this scan sets aside")
        #expect(literals.keys.count > 200, "found only \(literals.keys.count) keys")
        #expect(literals.unclassified.isEmpty, """
            a literal starts with a DARKBLOOM_ key and continues with other text; spell the key alone \
            (or interpolate its constant) so this scan can read it: \(literals.unclassified)
            """)
        let audit = Self.audit(literals)
        #expect(audit.undeclared.isEmpty, """
            read in the sources and declared in neither list, so an installed service never sees it. Add it to \
            LaunchAgent.passthroughEnvKeys if it must reach the service, or to LaunchAgent.unforwardedEnvKeyGroups \
            with the reason it must not: \(audit.undeclared)
            """)
        #expect(audit.declaredTwice.isEmpty, "declared more than once; keep one declaration: \(audit.declaredTwice)")
        #expect(audit.stale.isEmpty, "declared, but no source spells it any more; remove the entry: \(audit.stale)")
        #expect(audit.undeclaredPrefixes.isEmpty, """
            a key prefix this scan does not know. If keys are built from it (it ends in an interpolation, or in _ \
            outside hasPrefix), declare the family in LaunchAgent.unforwardedEnvKeyPrefixes or spell each key as \
            its own literal; if it is only a hasPrefix argument, add it to familyFilters here: \
            \(audit.undeclaredPrefixes)
            """)
        #expect(Set(audit.forwardedWithoutReader) == Self.forwardedForTheSDK, """
            forwarded keys that no provider source reads changed: \
            \(Set(audit.forwardedWithoutReader).symmetricDifference(Self.forwardedForTheSDK).sorted())
            """)
    }

    /// The defect this suite exists for: a key the request path reads, missing
    /// from the forward list. The image cap is the key that was once missing.
    @Test func aReadKeyMissingFromTheForwardListIsReported() throws {
        let imageCap = MediaIngest.maxImagesEnvironmentKey
        #expect(LaunchAgent.forwardedEnvKeys.contains(imageCap))
        let audit = Self.audit(try Self.scan(), forwarded: LaunchAgent.forwardedEnvKeys.subtracting([imageCap]))
        #expect(audit.undeclared == [imageCap])
    }

    @Test func theAuditNamesEachKindOfFault() {
        // The literals that are not variables are spelled and read, as in the sources.
        let audit = Self.audit(
            spelled: Self.notEnvironmentKeys.union(["DARKBLOOM_A", "DARKBLOOM_B", "DARKBLOOM_NEW", "DARKBLOOM_FAMILY_X"]),
            read: Self.notEnvironmentKeys.union(["DARKBLOOM_B", "DARKBLOOM_NEW", "DARKBLOOM_FAMILY_X"]),
            builtPrefixes: ["DARKBLOOM_FAMILY_", "DARKBLOOM_BUILT_"], filterPrefixes: Self.familyFilters,
            forwarded: ["DARKBLOOM_A", "DARKBLOOM_B"],
            unforwarded: ["DARKBLOOM_B", "DARKBLOOM_GONE", "DARKBLOOM_GONE", "DARKBLOOM_FAMILY_X"],
            unforwardedPrefixes: ["DARKBLOOM_FAMILY_", "DARKBLOOM_UNUSED_"])
        #expect(audit == Audit(
            undeclared: ["DARKBLOOM_NEW"],
            declaredTwice: ["DARKBLOOM_B", "DARKBLOOM_FAMILY_X", "DARKBLOOM_GONE"],
            stale: ["DARKBLOOM_GONE", "DARKBLOOM_UNUSED_"],
            forwardedWithoutReader: ["DARKBLOOM_A"],
            undeclaredPrefixes: ["DARKBLOOM_BUILT_"]))
    }

    /// A prefix is a filter only as the argument of `hasPrefix(`. Joined or
    /// interpolated it builds keys the scan cannot read, so it is reported
    /// even when the same text is a known family filter.
    @Test func aPrefixThatBuildsKeysIsNotExcusedAsAFilter() {
        var literals = Literals()
        literals.add(source: #"""
            for (key, value) in environment where key.hasPrefix("DARKBLOOM_CBV2_") { hash(key, value) }
            let joined = environment["DARKBLOOM_" + name], spliced = environment["DARKBLOOM_CBV2_\(model)_CAP"]
            let whole = environment["DARKBLOOM_WHOLE"]; print("DARKBLOOM_WHOLE is set")
            """#, file: "Reader.swift")
        #expect(literals.filterPrefixes == ["DARKBLOOM_CBV2_"])
        #expect(literals.builtPrefixes == ["DARKBLOOM_", "DARKBLOOM_CBV2_"])
        #expect(literals.keys == ["DARKBLOOM_WHOLE": ["Reader.swift"]])
        #expect(literals.unclassified.count == 1)
        #expect(Self.familyFilters.isSuperset(of: literals.builtPrefixes))
        #expect(Self.audit(literals).undeclaredPrefixes == ["DARKBLOOM_", "DARKBLOOM_CBV2_"])
    }

    /// The declarations describe what `passthroughEnvironment` does: with
    /// every key exported, exactly the forwarded ones are in the plist.
    @Test func theForwardedKeysAreWhatThePlistCarries() throws {
        let everyKey = Set(try Self.scan().keys.keys).union(LaunchAgent.forwardedEnvKeys)
            .union(["DARKBLOOM_CLUSTER_PREFIX_SSD_MIN_FREE_GB"])
        let shell = Dictionary(uniqueKeysWithValues: everyKey.map { ($0, "1") })
        let plist = LaunchAgent.passthroughEnvironment(from: shell, injected: [])
        // Some rules accept only a specific rollback value or a bounded integer.
        #expect(Set(plist.keys).isSubset(of: LaunchAgent.forwardedEnvKeys))
        for entry in LaunchAgentForwardingRegistry.providerServiceEntries where entry.rule == .exactValue {
            #expect(plist[entry.key] == "1", "missing literal passthrough for \(entry.key)")
        }
        let unforwarded = everyKey.subtracting(LaunchAgent.forwardedEnvKeys).subtracting(Self.notEnvironmentKeys)
        let withoutReason = unforwarded.filter { LaunchAgent.unforwardedReason(for: $0) == nil }.sorted()
        #expect(withoutReason.isEmpty, "not forwarded and without a reason: \(withoutReason)")
        let withReason = LaunchAgent.forwardedEnvKeys.filter { LaunchAgent.unforwardedReason(for: $0) != nil }.sorted()
        #expect(withReason.isEmpty, "forwarded and given a reason not to be: \(withReason)")
    }

    @Test func theOpenDecisionsOnlyShrink() {
        let open = Set(LaunchAgent.unforwardedEnvKeys.filter { $0.value == .undecided }.keys)
        #expect(open.subtracting(Self.openDecisions).isEmpty, """
            declared undecided, which is closed to new keys; forward it or give it a real reason: \
            \(open.subtracting(Self.openDecisions).sorted())
            """)
        #expect(Self.openDecisions.subtracting(open).isEmpty, """
            decided; remove it from openDecisions here: \(Self.openDecisions.subtracting(open).sorted())
            """)
        #expect(!LaunchAgent.unforwardedEnvKeyPrefixes.values.contains(.undecided))
    }

    /// `unforwardedReason(for:)` answers with a declared prefix the key starts
    /// with. Were one declared prefix to start with another, a key under both
    /// would get whichever the dictionary yields first.
    @Test func noDeclaredPrefixCoversAnother() {
        let prefixes = Array(LaunchAgent.unforwardedEnvKeyPrefixes.keys)
        let covered = prefixes.filter { prefix in prefixes.contains { $0 != prefix && prefix.hasPrefix($0) } }
        #expect(covered.isEmpty, """
            a declared prefix lies under another, so a key under both has no one reason; keep the wider \
            prefix or list the keys: \(covered.sorted())
            """)
    }
}
