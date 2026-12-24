// Copyright © 2026 Eigen Labs.
import Foundation

/// Inkling 2's own layer-submission stride. The SDK's
/// `DARKBLOOM_CBV2_LAYER_SUBMIT` sets it for every engine of the process,
/// Gemma's and Qwen4's included, so this key sets it for Inkling 2's engine
/// only, as `GemmaLayerSubmission` does for Gemma 4. Tokens are unaffected.
enum InklingLayerSubmission {
    /// An on word gives Inkling 2's engine the measured stride; `0`, `off`,
    /// `false`, `no`, unset or anything else leaves the SDK's default. A start
    /// sets it on an M5 Ultra and an M3 Ultra (`inklingDrafterSettings`).
    static let environmentKey = "DARKBLOOM_INKLING_LAYER_SUBMIT"
    /// The value `DARKBLOOM_CBV2_LAYER_SUBMIT=1` sets for every engine.
    static let measuredStride = 1

    /// The decision for one engine: Inkling 2's from its own key, any other
    /// model's from Gemma's rule, which leaves all but Gemma 4 alone.
    static func decide(
        modelID: String, chipName: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> GemmaLayerSubmission.Decision {
        guard Inkling2ModelIdentity.isServedModelID(modelID) else {
            return GemmaLayerSubmission.decide(modelID: modelID, chipName: chipName, environment: environment)
        }
        let sdkKey = GemmaLayerSubmission.sdkEnvironmentKey
        if let raw = environment[sdkKey], !raw.isEmpty {
            return .init(stride: nil, reason: "\(sdkKey) is set by the operator")
        }
        let value = (environment[environmentKey] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return ["1", "true", "yes", "on"].contains(value)
            ? .init(stride: measuredStride, reason: "\(environmentKey) on")
            : .init(stride: nil, reason: "\(environmentKey) off")
    }
}
