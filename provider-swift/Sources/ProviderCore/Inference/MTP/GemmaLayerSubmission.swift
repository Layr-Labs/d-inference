import Foundation
import Logging
import MLXLMCommon

/// Early layer submission for Gemma 4 26B QAT on M5 Ultra, Max, and Pro
/// (`CBv2EngineLoopConfig.layerSubmissionStride`).
///
/// The SDK's own switch, `DARKBLOOM_CBV2_LAYER_SUBMIT`, is process-wide: every
/// CBv2 engine in the process reads it. This one sets the stride on the exact
/// catalog Gemma 4 26B QAT build only, on M5 Ultra, Max, and Pro (GPU family
/// 17), through that engine's own loop configuration. A co-resident Inkling 2
/// or Qwen engine keeps the SDK default, and nothing is written to the process
/// environment.
///
/// `DARKBLOOM_GEMMA_LAYER_SUBMIT`: unset or empty follows `onByDefault`;
/// `0`, `false`, `no` or `off` (trimmed, any case) is the kill switch; any
/// other value turns it on. An operator's `DARKBLOOM_CBV2_LAYER_SUBMIT` (any
/// value) wins: the provider then sets nothing, and the SDK reads the
/// operator's value for every engine. Prompt steps keep the SDK's default
/// (decode-only): `layerSubmissionIncludesPrefill` is never set here.
enum GemmaLayerSubmission {
    static let environmentKey = "DARKBLOOM_GEMMA_LAYER_SUBMIT"
    static let sdkEnvironmentKey = "DARKBLOOM_CBV2_LAYER_SUBMIT"
    /// The measured stride: submit after every attention layer, the value
    /// `DARKBLOOM_CBV2_LAYER_SUBMIT=1` sets for every engine.
    static let measuredStride = 1
    /// This release's default for an unset switch.
    static let onByDefault = false

    struct Decision: Equatable, Sendable {
        /// The stride for this engine's loop configuration; nil leaves the
        /// SDK's default (its environment key) in place.
        let stride: Int?
        let reason: String
    }

    static func decide(
        modelID: String, chipName: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onByDefault: Bool = onByDefault
    ) -> Decision {
        guard modelID == MTPAcceptancePolicy.gemmaQATModelID else {
            return Decision(stride: nil, reason: "not the Gemma 4 26B QAT build")
        }
        switch parseChipIdentity(MTPAutomaticVerificationPolicy.resolvedChipName(chipName)) {
        case (.m5, .ultra), (.m5, .max), (.m5, .pro):
            break
        default:
            return Decision(stride: nil, reason: "not an M5 Ultra, Max, or Pro")
        }
        if let raw = environment[sdkEnvironmentKey], !raw.isEmpty {
            return Decision(stride: nil, reason: "\(sdkEnvironmentKey) is set by the operator")
        }
        let value = (environment[environmentKey] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if value.isEmpty {
            return onByDefault
                ? Decision(stride: measuredStride, reason: "\(environmentKey) default")
                : Decision(stride: nil, reason: "\(environmentKey) off by default")
        }
        if ["0", "false", "no", "off"].contains(value) {
            return Decision(stride: nil, reason: "\(environmentKey)=0")
        }
        return Decision(stride: measuredStride, reason: "\(environmentKey) on")
    }

    /// The engine's loop configuration as the production factory builds it,
    /// with `stride` applied (nil: the SDK's default).
    static func apply(_ stride: Int?, to config: inout CBv2EngineLoopConfig) {
        if let stride { config.layerSubmissionStride = stride }
    }

    static let logger = Logger(label: "darkbloom.GemmaLayerSubmission")

    /// The startup line for one engine: which stride it got, and why.
    static func startupLine(modelID: String, _ decision: Decision) -> String {
        "engine_v2: \(modelID) layer submission stride "
            + (decision.stride.map(String.init) ?? "sdk-default") + " (\(decision.reason))"
    }
}
