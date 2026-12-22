// Copyright © 2026 Eigen Labs.
import Foundation

/// The Qwen4-35B-A3B speed settings of the M5 Max: the M5 Ultra's, measured
/// there, without the ones that do not pay on it or reach other models. They
/// always take the shared form, so an M5 Max refuses no model for them.
extension SDKFeatureDefaults {
    /// Exactly `0` leaves an M5 Max at the SDK's defaults.
    public static let m5MaxProfileKey = "DARKBLOOM_QWEN4_M5_MAX_PROFILE"

    /// Prompts keep the 4,096-token chunks and are read one at a time: smaller
    /// chunks change answers, and reading three side by side delays the first
    /// token of a request that would have started alone. Drafts beside a request
    /// that follows a grammar were measured on the M5 Ultra only.
    static let m5MaxLeftOutKeys: Set<String> = slotShippingKeys.union(["DARKBLOOM_QWEN4_MTP_GRAMMAR_ALONE"])

    static let m5MaxSettings: [String: String] = shippingSettings
        .filter { !m5MaxLeftOutKeys.contains($0.key) && shippingScope($0.key) != .aloneOnly }
        .mapValues(\.value)
}
