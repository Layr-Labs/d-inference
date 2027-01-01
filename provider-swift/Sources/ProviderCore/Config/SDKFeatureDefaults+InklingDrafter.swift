// Copyright © 2026 Eigen Labs.

/// Inkling 2 Mini's small drafter, on by default on every chip; its fixed draft
/// count (`inklingFixedCount`) on an M5 Ultra, an M5 Max and an M3 Ultra only.
extension SDKFeatureDefaults {
    /// Read by Inkling 2 alone: the names below by its own files, the adaptive
    /// draft count and the command buffers in shared code that asks whether the
    /// model is Inkling 2. `DARKBLOOM_CBV2_LAYER_SUBMIT` would reach every
    /// engine, so Inkling's gets its stride from `InklingLayerSubmission`.
    ///
    /// Answers stay those of 0.11.0: every draft is verified exactly. `rollback`
    /// is what the switch does unset, given the rest.
    static let inklingDrafterSettings: [ShippingSetting] = [
        // Up to seven drafts, each request's count following what it accepts.
        ShippingSetting(key: Inkling2MTPProfilePolicy.fixedDraftKey, value: "7", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_ADAPTIVE_DEPTH", value: "1", rollback: "0"),
        // The drafter in fewer bits: draft block, attention, base head, folded head.
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_BITS", value: "6", rollback: "16"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_ATTN_BITS", value: "8", rollback: "16"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_APPROX_BASE", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_BASE_BITS", value: "6", rollback: "4"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_FOLD_BITS", value: "4", rollback: "16"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_CTX_Q8", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_SHORTLIST", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_FUSED_KERNELS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_LAST_TRIM", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_EARLY_CTX", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_MTP_CB_OPS", value: "80", rollback: "400"),
        ShippingSetting(key: InklingLayerSubmission.environmentKey, value: "1", rollback: "0"),
        // What was compared ran with rows left out, as before, and without the
        // second candidate, which could change a word.
        ShippingSetting(key: "DARKBLOOM_INKLING2_ROW_SKIP", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_SIBLING_VERIFY", value: "0", rollback: "1"),
    ]

    static let inklingDrafterKeys: [String] = inklingDrafterSettings.map(\.key)
    static let inklingDrafterValues = Dictionary(
        uniqueKeysWithValues: inklingDrafterSettings.map { ($0.key, $0.value) })

    /// The part `DARKBLOOM_FASTER_0113=0` takes back. Leaving rows out is what
    /// 0.11.2 did, and turning the second candidate off repairs answers.
    static let inklingDrafterSpeed: Set<String> = Set(inklingDrafterKeys).subtracting([
        "DARKBLOOM_INKLING2_ROW_SKIP", "DARKBLOOM_INKLING2_SIBLING_VERIFY",
    ])
}
