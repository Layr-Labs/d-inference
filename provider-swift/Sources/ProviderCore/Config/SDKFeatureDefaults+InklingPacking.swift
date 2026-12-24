// Copyright © 2026 Eigen Labs.

/// Inkling 2 Mini's attention weights packed without loss, on by default on an
/// M3 Ultra only: the one chip its speed was measured on. Off on every other.
extension SDKFeatureDefaults {
    /// Read by Inkling 2's own files alone, and only together what was measured:
    /// the first turns packing on, the second keeps nothing but the tiles, and the
    /// zeros leave out the codecs that would come on with the first and hold
    /// gigabytes. Without the first none of the others does anything, so an
    /// operator's `DARKBLOOM_INKLING2_LOSSLESS_CODEC=0` turns all of it off.
    ///
    /// Answers stay the same: every packed weight is compared with the original
    /// while it is built. The tiles (972 MB) are built while the model loads and
    /// counted in its memory (`ModelResidentExtras`). `rollback` is what the
    /// switch does unset.
    static let inklingPackingSettings: [ShippingSetting] = [
        ShippingSetting(key: "DARKBLOOM_INKLING2_LOSSLESS_CODEC", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_PACKED_TILES_ONLY", value: "1", rollback: "0"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_PREFILL_UNEMBED", value: "0", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_EXPERT_WTILE_UP", value: "0", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_EXPERT_WTILE_DOWN", value: "0", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_DEC_BITREV", value: "0", rollback: "1"),
        ShippingSetting(key: "DARKBLOOM_INKLING2_MX_PLANE", value: "0", rollback: "1"),
    ]

    static let inklingPackingKeys: [String] = inklingPackingSettings.map(\.key)
    static let inklingPackingValues = Dictionary(
        uniqueKeysWithValues: inklingPackingSettings.map { ($0.key, $0.value) })
}
