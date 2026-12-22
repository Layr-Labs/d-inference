import Foundation
import MLXLMCommon
import MLXLMServer

// MARK: - Normalized inference-error classification (DAR-341)
//
// gpt-oss returns 500s from two distinct, otherwise-indistinguishable Jinja
// failure modes:
//   1. DAR-341: the Harmony template `raise_exception`s because an assistant
//      message's content/thinking carries raw `<|channel|>` tags.
//   2. DAR-329: the swift-jinja null-bridge crash ("Cannot convert value of
//      type … to Jinja Value").
// Durable telemetry only sees a generic 500 + a lossy error string, so these
// are indistinguishable after the fact. We classify on the PROVIDER — at the
// catch site where the real `Error` object (and its rich `String(describing:)`
// text) is still in scope — into a small normalized vocabulary and ship ONLY
// that enum string to the coordinator. Request content is never transmitted or
// logged (E2E privacy).
//
// The emitted vocabulary MUST stay in lockstep with the coordinator's Go
// `error_reason` field (`coordinator/api/route_outcome.go`
// validInferenceErrorReasons). The closed enum in `InferenceFailure.swift`
// is the source used by both typed classification and pre-content deadline
// admission. nil ⇒ unclassifiable (the coordinator derives a reason from
// status/class). Do not emit free-form provider-side values.

/// Classify a TYPED engine error into the shared `error_reason` vocabulary,
/// or nil. Type-driven only (no string scans), so it is safe at catch sites
/// where haystack matching could misfire — e.g. the mid-stream generation
/// catch, whose engine error text must never accidentally classify as a
/// template failure (the coordinator terminally rejects jinja_* reasons, E4).
func classifyTypedInferenceErrorReason(_ error: Error) -> InferenceErrorReason? {
    if let engineError = error as? MultiModelBatchSchedulerEngineError,
        case .toolChoiceViolation = engineError
    {
        // E5: the model failed the forced tool_choice contract (missing /
        // disallowed call, or over-limit deferred prose) — output-dependent,
        // never a provider fault.
        return .toolNoncompliance
    }
    // Thrown only while a prompt is prepared, for a template failure.
    if error is Gemma4UnsupportedToolSchema { return .jinjaTemplate }
    if let serviceError = error as? MLXOpenAIServiceError {
        switch serviceError {
        case .invalidResponseFormatOutput, .multipleToolCallsNotAllowed:
            // Response-format validation and parallel-tool enforcement inspect
            // sampled model output. Another sample/provider can comply, so
            // these share the retryable non-provider-fault reason above.
            return .toolNoncompliance
        case .responseFormatCutOffByMaxTokens:
            // The request's own max_tokens ended the answer; the same budget
            // ends it on another provider too.
            return .clientError
        case .embeddingsNotConfigured, .responseNotFound:
            break
        }
    }
    return nil
}

/// The check behind a `tool_noncompliance` error, or nil for any other error.
/// Type-driven like the reason above; within a tool-choice violation only the
/// engine-authored text is read, and anything unrecognized is `other`.
func classifyToolNoncomplianceCheck(_ error: Error) -> ToolNoncomplianceCheck? {
    if let serviceError = error as? MLXOpenAIServiceError {
        switch serviceError {
        case .invalidResponseFormatOutput: return .responseFormat
        case .multipleToolCallsNotAllowed: return .parallel
        default: return nil
        }
    }
    guard let engineError = error as? MultiModelBatchSchedulerEngineError,
        case .toolChoiceViolation(let message) = engineError
    else { return nil }
    return ToolNoncomplianceCheck(violation: message)
}

extension ToolNoncomplianceCheck {
    static let undeclaredNameViolation = "model emitted an undeclared tool call"
    static let schemaViolation = "tool call arguments do not satisfy the declared schema"
    static let parallelViolation = "parallel tool calls are disabled for this request"

    static func streamedCallViolation(_ failure: ToolCallStreamFailure) -> String {
        streamedCallViolationPrefix + failure.rawValue
    }

    private static let streamedCallViolationPrefix = "streamed tool call output was "

    /// Maps the fixed violation texts of `ToolConstraintValidation`,
    /// `NativeToolStreamRouter` and the native output owners.
    init(violation message: String) {
        let prefix = Self.streamedCallViolationPrefix
        if message.hasPrefix(prefix),
            let failure = ToolCallStreamFailure(rawValue: String(message.dropFirst(prefix.count)))
        {
            switch failure {
            case .malformed: self = .malformed
            case .diverged: self = .diverged
            case .unterminated: self = .unterminated
            }
            return
        }
        switch message {
        case Self.undeclaredNameViolation: self = .undeclaredName
        case Self.schemaViolation: self = .schema
        case Self.parallelViolation: self = .parallel
        case _ where message.hasPrefix("tool_choice none") || message.hasPrefix("model did not emit")
            || message.hasPrefix("forced tool_choice"):
            self = .forcedChoice
        case _ where message.hasPrefix("native "): self = .nativeOutput
        default: self = .other
        }
    }
}

/// Classify an inference `Error` into the shared normalized `error_reason`
/// vocabulary, or nil when it cannot be confidently classified.
///
/// Pure + side-effect-free: inspects only the error's concrete type and
/// textual descriptions, never any request/message content.
func classifyInferenceErrorReason(_ error: Error) -> InferenceErrorReason? {
    // Typed classifications win before any string scan.
    if let typed = classifyTypedInferenceErrorReason(error) {
        return typed
    }
    // `String(describing:)` carries the RICH template text (e.g. the Harmony
    // "...passed a message containing <|channel|> tags in the content field..."
    // message) that `localizedDescription` collapses to the lossy
    // "(Jinja.TemplateException error 1.)". Inspect both, plus the fully-
    // qualified type name, so a TemplateException is still recognized when its
    // localized form is lossy.
    let described = String(describing: error)
    let localized = error.localizedDescription
    let typeName = String(reflecting: type(of: error))
    let haystack = described + "\n" + localized + "\n" + typeName

    // DAR-341 — Harmony assistant message carried raw <|channel|> tags. MUST be
    // checked BEFORE the generic jinja_template branch (this is itself a
    // TemplateException, so it would otherwise be swallowed there).
    if haystack.contains("containing <|channel|> tags")
        || (haystack.contains("<|channel|>")
            && (haystack.contains("tags in the content")
                || haystack.contains("tags in the thinking"))) {
        return .jinjaChannelTags
    }

    // DAR-329 — swift-jinja null-bridge crash.
    if haystack.contains("Cannot convert value of type") && haystack.contains("Jinja Value") {
        return .jinjaNullBridge
    }

    // Any other Jinja / template render failure.
    if haystack.contains("TemplateException") || haystack.contains("Jinja") {
        return .jinjaTemplate
    }

    return nil
}

/// Privacy-safe diagnostic helper: locate the FIRST chat message whose textual
/// fields carry a raw Harmony `<|channel|>` tag, returning ONLY its index and
/// closed role category. Both message content and arbitrary caller-authored
/// role strings are deliberately never returned (or logged) — only the bounded
/// location, so a channel-tags template failure can be pinpointed without
/// exposing prompt text.
///
/// `messages` is the chat-template dict shape (`["role": ..., "content": ...,
/// "reasoning_content": ...]`) — the same representation handed to
/// `applyChatTemplate`. Scans the `content`, `thinking`, and `reasoning_content`
/// string fields, mirroring the fields the Harmony template rejects.
func offendingHarmonyMessageLocation(
    in messages: [[String: any Sendable]]
) -> (index: Int, role: String)? {
    let marker = "<|channel|>"
    let textKeys = ["content", "thinking", "reasoning_content"]
    for (index, message) in messages.enumerated() {
        for key in textKeys {
            if let text = message[key] as? String, text.contains(marker) {
                let role: String
                switch (message["role"] as? String)?.lowercased() {
                case "system": role = "system"
                case "developer": role = "developer"
                case "user": role = "user"
                case "assistant": role = "assistant"
                case "tool": role = "tool"
                default: role = "unknown"
                }
                return (index: index, role: role)
            }
        }
    }
    return nil
}
