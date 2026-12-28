// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXVLM

/// `DARKBLOOM_FINAL_MEDIA_REFUSALS`: media that every provider refuses the same
/// way is the request's own 400 (`invalid_media`). Off (`0`, `false`, `no`,
/// `off`): the failures `covers` names are the retryable
/// `media_preparation_refused` again, as in 0.11.2. On by default; read once per
/// process; the LaunchAgent forwards it.
enum FinalMediaRefusals {
    static let environmentKey = "DARKBLOOM_FINAL_MEDIA_REFUSALS"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    /// What `Qwen3VLMediaProcessor.imageGrid` says about an aspect ratio above
    /// 200:1 on the checkpoint image path. 0.11.2's library threw an internal
    /// geometry error there.
    static let qwenAspectRatioDetail = "Qwen image has unsupported dimensions"

    /// Whether 0.11.2 answered `error` with the retryable refusal although
    /// `MediaFailure.disposition(of:)` now has another answer for it.
    static func covers(_ error: Error) -> Bool {
        if error is VideoReaderFailure { return false }
        if error is Inkling2ImageLimitError { return true }
        if case .imageProcessingFailure(let detail)? = error as? VLMError { return detail == qwenAspectRatioDetail }
        if let failure = error as? EngineV2VisionPrefillError {
            switch failure {
            case .towerBudgetExceeded(.artifact, _), .videoPlaceholderUnavailable: return true
            case .unsupportedMedia(let detail): return detail == EngineV2VisionPrefill.qwen4UnsupportedVideoDetail
            default: return false
            }
        }
        return MediaFailure.readerFailure(in: error) != nil || MediaFailure.isUnexplainedReaderError(error)
    }
}
