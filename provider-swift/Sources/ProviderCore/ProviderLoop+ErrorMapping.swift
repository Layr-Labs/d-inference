// Error → HTTP status mapping for inference responses. Split out of
// `ProviderLoop.swift` because the switch is a pure mapping function
// that the standalone HTTP server (`CORSResponder`) also depends on,
// and grouping it with the other request-side helpers keeps the
// status-code contract navigable in one place.

import Foundation
import MLXLMServer

extension ProviderLoop {

    /// Convert any thrown error into the closed provider/coordinator contract.
    /// Raw descriptions are used only by the existing in-process classifier;
    /// neither the returned value nor any downstream sink can carry them.
    /// `qwen4MoE`: a coordinator request to Qwen4-35B-A3B (by its model type,
    /// `ExceedsNodeReason.applies`), the only one whose could-never-fit refusal
    /// reads `request_exceeds_node`. Every provider call site passes it.
    static func sanitizedInferenceFailure(
        from error: Error,
        phase: InferenceFailurePhase,
        errorReason: InferenceErrorReason? = nil,
        qwen4MoE: Bool = false
    ) -> InferenceFailure {
        if ProviderStreamErrorArchitecture.enabled {
            return ProviderStreamErrorArchitecture.sanitizedFailure(
                from: error, phase: phase, errorReason: errorReason, qwen4MoE: qwen4MoE)
        }
        let statusCode = mapInferenceErrorToStatus(error)
        let terminal = inferenceTerminalMetadata(from: error)
        let reason = errorReason ?? boundedInferenceErrorReason(
            from: error, terminalCause: terminal.cause, qwen4MoE: qwen4MoE)
        let code = inferenceFailureCode(
            from: error,
            statusCode: statusCode,
            phase: phase,
            errorReason: reason)
        return InferenceFailure(
            code: code,
            statusCode: statusCode,
            errorReason: reason,
            terminalCause: terminal.cause,
            attemptUsage: terminal.usage,
            toolCheck: reason == .toolNoncompliance ? classifyToolNoncomplianceCheck(error) ?? .other : nil,
            refusal: promptRefusal(from: error, code: code))
    }

    /// A client refusal inside the inference task: an `invalid_request`
    /// failure, or a template failure on a tool's schema, whose typed error
    /// names one. It is logged and sent on the frame; every other failure
    /// keeps its bare category.
    static func promptRefusal(from error: Error, code: InferenceFailureCode) -> InferenceRefusalReason? {
        guard code == .invalidRequest || error is Gemma4UnsupportedToolSchema else { return nil }
        return InferenceRefusalReason(promptRefusal: error)
    }

    /// Map rich in-process errors onto the bounded diagnostic vocabulary. The
    /// associated strings are inspected only to recognize engine-authored
    /// markers; no source string is returned, logged, or serialized.
    static func boundedInferenceErrorReason(
        from error: Error,
        terminalCause: InferenceTerminalCause?,
        qwen4MoE: Bool
    ) -> InferenceErrorReason? {
        if error is CancellationError { return .cancelled }
        if error is PreContentDeadlineFailure { return .deadlineUnreachable }
        if let typed = classifyTypedInferenceErrorReason(error) { return typed }
        if let cause = terminalCause {
            switch cause {
            case .admissionTimeout:
                return .capacityTimeout
            case .cancelled:
                return .cancelled
            case .prefillStall, .decodeStall, .safetyDeadline,
                .backpressureTimeout, .watchdog, .engineError:
                return nil
            }
        }
        guard let engineError = error as? MultiModelBatchSchedulerEngineError else {
            return nil
        }
        switch engineError {
        case .modelNotLoaded, .noModelLoadedForTokenization:
            return .modelLoad
        case .invalidRole, .invalidToolPayload, .missingUserQuery, .mediaRoleNotRendered, .unsupportedReasoningEffort,
            .conflictingReasoningEfforts, .mediaUnsupportedByModel, .multimodalRejected,
            .advertisedContextExceeded, .unsupportedOutputControl:
            return .clientError
        case .promptExceedsContext:
            // A prompt that fills this Mac's window: the pair's frame for the
            // same bound (`ContextRefusalAsPair`, TESTAUDIT PE-1), so the
            // failure code is `capacity`; off, a client error as before.
            return ContextRefusalAsPair.enabled ? .requestExceedsContext : .clientError
        case .toolChoiceViolation:
            return .toolNoncompliance
        case .queueFull:
            return .queueFull
        case .tokenBudgetExhausted(let message):
            return boundedCapacityReason(from: message, fallback: .tokenBudgetExhausted, qwen4MoE: qwen4MoE)
        case .mediaMemoryUnavailable:
            return .mediaMemoryUnavailable
        case .mediaPreparationRefused:
            return .mediaPreparationRefused
        case .requestRejected(let message):
            let lower = message.lowercased()
            if lower.contains("duplicate request id") {
                return .clientError
            }
            return boundedCapacityReason(from: message, fallback: .capacityBusy, qwen4MoE: qwen4MoE)
        case .generationFailed, .platformTerminal:
            return nil
        case .distributedRequestRefused(let refusal, _):
            return refusal.exceedsContext ? .requestExceedsContext : .clientError
        }
    }

    private static func boundedCapacityReason(
        from engineMessage: String,
        fallback: InferenceErrorReason,
        qwen4MoE: Bool
    ) -> InferenceErrorReason {
        let message = engineMessage.lowercased()
        if message.contains("context length") || message.contains("context window") {
            return .requestExceedsContext
        }
        // Larger than this Mac's slot holds with nothing else running: this
        // node can never serve it (`ExceedsNodeReason`; Qwen4-35B-A3B only).
        if qwen4MoE, ExceedsNodeReason.enabled, OwnerMemoryRefusal(refusal: engineMessage) == .exceedsIdle {
            return .requestExceedsNode
        }
        if message.contains("active token budget")
            || message.contains("shared kv budget")
            || (message.contains("request requires") && message.contains("available"))
        {
            return .requestExceedsNodeBudget
        }
        if message.contains("queue full") {
            return .queueFull
        }
        if message.contains("capacity exhausted")
            || message.contains("insufficient global kv cache headroom")
        {
            return .capacityBusy
        }
        return fallback
    }

    static func inferenceFailureCode(
        from error: Error,
        statusCode: UInt16,
        phase: InferenceFailurePhase,
        errorReason: InferenceErrorReason?
    ) -> InferenceFailureCode {
        if error is CancellationError { return .cancelled }
        if errorReason == .cancelled { return .cancelled }
        if errorReason == .modelLoad { return .modelUnavailable }
        if errorReason == .toolNoncompliance {
            return .generationFailure
        }
        if errorReason == .capacityTimeout
            || errorReason == .queueFull
            || errorReason == .tokenBudgetExhausted
            || errorReason == .mediaMemoryUnavailable
            || errorReason == .mediaPreparationRefused
            || errorReason == .requestExceedsContext
            || errorReason == .requestExceedsNode
            || errorReason == .requestExceedsNodeBudget
            || errorReason == .requestExceedsBatchTokenBudget
            || errorReason == .capacityBusy
            || errorReason == .deadlineUnreachable
        {
            return .capacity
        }
        if errorReason == .jinjaChannelTags
            || errorReason == .jinjaNullBridge
            || errorReason == .jinjaTemplate
        {
            return .templateRender
        }

        if let mediaError = error as? MediaIngest.MediaError {
            switch mediaError {
            case .mediaTooLarge:
                return .mediaTooLarge
            case .unsupportedMedia:
                return .unsupportedMedia
            case .malformedDataURI,
                .base64DecodeFailed,
                .percentDecodeFailed,
                .imageDecodeFailed,
                .invalidURL:
                return .invalidMedia
            }
        }

        if let engineError = error as? MultiModelBatchSchedulerEngineError {
            switch engineError {
            case .modelNotLoaded, .noModelLoadedForTokenization:
                return .modelUnavailable
            case .invalidRole, .invalidToolPayload, .missingUserQuery, .mediaRoleNotRendered,
                .unsupportedReasoningEffort, .conflictingReasoningEfforts, .advertisedContextExceeded, .promptExceedsContext,
                .unsupportedOutputControl:
                return .invalidRequest
            case .toolChoiceViolation, .generationFailed:
                return .generationFailure
            case .queueFull, .tokenBudgetExhausted, .mediaMemoryUnavailable, .mediaPreparationRefused,
                .requestRejected:
                return .capacity
            case .mediaUnsupportedByModel:
                return .unsupportedMedia
            case .multimodalRejected:
                return .invalidMedia
            case .distributedRequestRefused:
                return .invalidRequest
            case .platformTerminal(let cause, _, _):
                switch cause {
                case .admissionTimeout:
                    return .capacity
                case .cancelled:
                    return .cancelled
                case .safetyDeadline, .backpressureTimeout, .prefillStall,
                    .decodeStall, .watchdog, .engineError:
                    return .generationFailure
                }
            }
        }

        // `.clientError` is also used as the diagnostic reason for typed media
        // failures. Keep its generic fallback after the concrete media switches
        // so it cannot erase their distinct wire codes.
        if errorReason == .clientError {
            return .invalidRequest
        }
        if phase == .modelLoad { return .modelUnavailable }
        switch statusCode {
        case 400, 422:
            return .invalidRequest
        case 404:
            return .modelUnavailable
        case 429, 503:
            return .capacity
        default:
            return phase == .streamStart || phase == .generation
                ? .generationFailure
                : .internalFailure
        }
    }

    /// Map an error thrown by `MLXOpenAIService` /
    /// `MultiModelBatchSchedulerEngine` to an HTTP-style status code
    /// the coordinator can forward to the consumer. Unmapped errors
    /// fall through to 500.
    ///
    /// I2: the catch-all wrapper previously collapsed every error from
    /// the streaming pipeline into HTTP 500. That hid 4xx-class signals
    /// (e.g. an invalid response_format request) behind a generic
    /// server-error response and made debugging harder. Now we switch
    /// on the concrete error type so the coordinator can forward an
    /// accurate status to the consumer.
    ///
    /// P2 #4 / P2 #5 / P2 #6: the typed scheduler-side admission
    /// errors and the legacy-role rejection are mapped here so the
    /// retry/backoff semantics that existed before the MLXLMServer
    /// adoption are preserved (queue full = 429, token budget /
    /// capacity-timeout = 503, invalid role = 400, model not found =
    /// 404).
    static func mapInferenceErrorToStatus(_ error: Error) -> UInt16 {
        // Task cancellation is the CALLER going away (consumer cancel /
        // coordinator disconnect propagated via handleCancellation's
        // task.cancel()), never a provider fault: 499 (client closed
        // request), matching the mid-stream cancel terminal's wire shape.
        // The coordinator-path pre-stream catch special-cases this before
        // mapping (canonical "request cancelled" + the cancellations stat);
        // this entry is defense-in-depth for every other mapper call site
        // (the standalone --local HTTP path) so a cancel can never surface
        // as a 500 provider error anywhere.
        if error is CancellationError {
            return 499
        }
        if error is PreContentDeadlineFailure {
            return 503
        }
        // Request shape the shared preparation refuses before any engine work
        // (a negative output limit, a content part type no engine serves).
        if error is OpenAIRequestValidationError {
            return 400
        }
        if error is Gemma4UnsupportedToolSchema {
            return 422
        }
        if let svcErr = error as? MLXOpenAIServiceError {
            switch svcErr {
            case .invalidResponseFormatOutput, .multipleToolCallsNotAllowed, .responseFormatCutOffByMaxTokens:
                return 422
            case .embeddingsNotConfigured:
                return 501
            case .responseNotFound:
                return 404
            }
        }
        if let engErr = error as? MultiModelBatchSchedulerEngineError {
            switch engErr {
            case .modelNotLoaded:
                return 404
            case .noModelLoadedForTokenization:
                return 404
            case .invalidRole:
                return 400
            case .invalidToolPayload, .missingUserQuery, .mediaRoleNotRendered:
                return 400
            case .unsupportedReasoningEffort, .conflictingReasoningEfforts:
                return 400
            case .advertisedContextExceeded, .promptExceedsContext, .unsupportedOutputControl:
                return 400
            case .toolChoiceViolation:
                // The MODEL failed the forced tool_choice contract — output-
                // dependent, so a re-sample / another provider can comply.
                // 422 keeps it on the coordinator's normal bounded-failover
                // path (never the terminal client-error stop set) and out of
                // the 5xx provider-fault classes (E5).
                return 422
            case .queueFull:
                return 429
            case .tokenBudgetExhausted:
                return 503
            case .mediaMemoryUnavailable, .mediaPreparationRefused:
                return 503
            case .requestRejected:
                return 503
            case .mediaUnsupportedByModel:
                // Client fault: media sent to a non-VLM model. Fails
                // identically on retry, so 400 (not a 5xx/retry signal).
                return 400
            case .multimodalRejected:
                // v2 engine rejected the media submission at submit time
                // (bad spans / embedding mismatch / block over the per-step
                // budget / non-multimodal model or backend), or the routing
                // engine's deterministic media faults (every media part on a
                // non-user role, a shape the family rejects, media the
                // processor cannot resize or decode —
                // `EngineV2VisionPrefill.clientFault(for:)`). Deterministic
                // for this request/engine pairing — 400, never a retry signal.
                // (Other provider-side construction failures refuse loudly
                // as `.mediaPreparationRefused` → 503 so the coordinator
                // reroutes; the pre-release legacy fallback is gone.)
                return 400
            case .generationFailed:
                return 500
            case .distributedRequestRefused:
                // Deterministic for the request on this pair: a client error.
                return 400
            case .platformTerminal(let cause, _, _):
                // Client-facing status only — the coordinator's HEALTH
                // decisions key off `terminal_cause`, not this code. NEVER 429:
                // the incident report forbids relabeling a policy timeout as a
                // rate limit.
                switch cause {
                case .admissionTimeout:
                    // Capacity wait before engine admission — retry once
                    // capacity frees (matches the token-budget 503 posture).
                    return 503
                case .safetyDeadline, .backpressureTimeout:
                    // Time-bound platform terminals → gateway timeout.
                    return 504
                case .prefillStall, .decodeStall, .watchdog:
                    // Engine progress faults → server error.
                    return 500
                case .cancelled:
                    // Client-closed request (defense-in-depth; the provider
                    // tags cancels 499 directly, not via this enum).
                    return 499
                case .engineError:
                    return 500
                }
            }
        }
        // VLM inline-media decode errors are client faults (a malformed,
        // oversized, or non-`data:` payload the caller controls) → 400.
        // These propagate up from `MediaIngest.stream`'s
        // `continuation.finish(throwing:)` through the engine wrapper.
        if let mediaErr = error as? MediaIngest.MediaError {
            switch mediaErr {
            case .malformedDataURI,
                .base64DecodeFailed,
                .percentDecodeFailed,
                .imageDecodeFailed,
                .invalidURL,
                .mediaTooLarge,
                .unsupportedMedia:
                return 400
            }
        }
        return 500
    }

    /// Extract the typed terminal cause and engine-reconciled usage from an
    /// inference error, for the optional `terminal_cause`/`attempt_usage`
    /// fields on the outgoing `inference_error`. Only a CBv2 platform/engine
    /// terminal carries them; every other error returns (nil, nil) so the wire
    /// message stays byte-identical to the legacy shape.
    static func inferenceTerminalMetadata(
        from error: Error
    ) -> (cause: InferenceTerminalCause?, usage: UsageInfo?) {
        if let engErr = error as? MultiModelBatchSchedulerEngineError,
            case .platformTerminal(let cause, _, let usage) = engErr
        {
            return (cause, usage)
        }
        return (nil, nil)
    }

    static func isStreamClosedWithoutTerminal(_ error: Error) -> Bool {
        if let engineError = error as? MultiModelBatchSchedulerEngineError,
           case .generationFailed(let message) = engineError
        {
            return message == "request stream closed by engine teardown"
        }
        return false
    }
}
