// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// The local API's plain answer when the model's own output broke the
/// request's contract: a `response_format` answer that is not the requested
/// JSON, or a second call under `parallel_tool_calls: false`. The response is
/// 422 `invalid_request_error` with code `tool_noncompliance`, the closed code
/// the SDK's stream frames (`StreamFailureClass`) and the coordinator give the
/// same refusals, and a fixed message naming the contract. It never quotes the
/// request or the output. Before, it said "Internal inference failure.", which
/// reads as a server fault for what is a model-output check another sample can
/// pass (QUAL F34, OpenRouter conformance item 16).
///
/// `DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE`: on by default; `0`, `off`, `false` or
/// `no` (trimmed, any letter case) restores the earlier message without a code.
/// Read once per process; the LaunchAgent forwards it.
enum LocalNoncomplianceRefusal {
    static let environmentKey = "DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    static func isEnabled(_ value: String?) -> Bool {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !["0", "off", "false", "no"].contains(value)
    }

    static let code = "tool_noncompliance"
    static let responseFormatMessage =
        "The model's answer did not match the requested response_format. Another attempt may succeed."
    static let parallelToolCallsMessage =
        "The model returned more than one tool call, but parallel_tool_calls is false. Another attempt may succeed."

    /// The fixed message and code for a refusal of the model's output, or nil
    /// for any other service error (and for every error while off).
    static func refusal(for error: MLXOpenAIServiceError,
                        enabled: Bool = enabled) -> (message: String, code: String)? {
        guard enabled else { return nil }
        switch error {
        case .invalidResponseFormatOutput: return (responseFormatMessage, code)
        case .multipleToolCallsNotAllowed: return (parallelToolCallsMessage, code)
        default: return nil
        }
    }
}
