// Copyright © 2026 Eigen Labs.
//
// Typed errors emitted by ``MultiModelBatchSchedulerEngine`` and the
// generation-message parser that promotes structured `.error(...)` payloads
// into those typed cases.
//
// Split out of `MultiModelBatchSchedulerEngine.swift` so the error
// surface and its message-prefix dictionary stay self-contained and
// independently navigable; the engine itself only depends on the
// public cases here.

import Foundation

/// Errors surfaced by ``MultiModelBatchSchedulerEngine`` that map to
/// HTTP-status-bearing OpenAI error responses upstream.
///
/// EngineV2Bridge emits `.error(String)` events with structured message
/// prefixes; the adapter translates those into
/// typed cases here so ``ProviderLoop/mapInferenceErrorToStatus(_:)``
/// can return retry/backoff-bearing status codes (429/503) instead of
/// collapsing every admission failure into a generic 500.
public enum MultiModelBatchSchedulerEngineError: Error, LocalizedError, Equatable {
    /// The request named a model that is not currently resident.
    case modelNotLoaded(String)
    /// The scheduler emitted an `.error` event during generation that
    /// did not match any of the structured admission/capacity prefixes
    /// below. Treated as a generic 500 by the status mapper.
    case generationFailed(String)
    /// `tokenize`/`detokenize`/`applyTemplate` were called but no model
    /// is loaded, so we have no tokenizer to hand off to upstream.
    case noModelLoadedForTokenization
    /// Inbound request named a chat role we do not recognise (i.e. it
    /// is not one of `system`/`user`/`assistant`/`tool`). Surfaced as
    /// 400 so callers can fix the role rather than the previous silent
    /// coercion to `user` that changed prompt semantics.
    case invalidRole(String)
    /// Tool-bearing chat payload violates the chat-template invariants
    /// before generation begins. Surfaced as 400 so malformed OpenAI
    /// histories do not trip model-specific Jinja assertions as provider
    /// 500s. `refusal` names the closed reason `darkbloom logs` shows; the
    /// message never reaches a log or the wire.
    case invalidToolPayload(String, refusal: InferenceRefusalReason? = nil)
    /// A model that reasons received an effort that is none of the seven
    /// names (`ReasoningEffort`), in `field`. Deterministic request error,
    /// before template rendering; the message names only the field and the
    /// accepted names, so a client may be shown it.
    case unsupportedReasoningEffort(ReasoningEffortField)
    /// Nemotron 3.5 Super received `reasoning_effort` and `reasoning.effort`
    /// that differ: it reads both and doesn't choose one. Deterministic
    /// request error, before template rendering; the message names only the
    /// two fields and the accepted names, so a client may be shown it.
    case conflictingReasoningEfforts
    /// The MODEL failed to satisfy the request's forced `tool_choice`
    /// contract, or the inference-time grammar reached an impossible state.
    /// This depends on what the model GENERATED —
    /// a re-sample (or another provider) can comply — so it surfaces as 422
    /// with error_reason "tool_noncompliance" (E5), which stays on the
    /// coordinator's normal bounded-failover path, NOT as a generic 500
    /// that burns provider reputation.
    case toolChoiceViolation(String)
    /// Admission rejection caused by KV capacity / global KV-cache
    /// headroom. Surfaces as 503 so clients back off and retry once
    /// capacity frees up.
    case tokenBudgetExhausted(String)
    /// This request's media preparation could not finish on this machine now:
    /// it could not reserve memory, its video or audio reader failed twice
    /// with a transient decoder fault (`VideoReaderFailure.isTransient`), or
    /// Nemotron Super's decode allowance ran out. Text/KV capacity is not
    /// disproven; another provider may prepare the same media. Error reason
    /// `media_memory_unavailable`, which the coordinator re-routes without a
    /// capacity strike or a budget clamp.
    case mediaMemoryUnavailable
    /// Media preparation failed on this machine for a cause that is not the
    /// request's media and not this slot's text/KV capacity: the vision tower's
    /// budget on this GPU, an MLX allocation or fault, a processor or span
    /// mismatch (`EngineV2VisionPrefill.constructionRefusal`). Another provider
    /// may prepare the same media, so 503 with error reason
    /// `media_preparation_refused`. `message` holds content-free detail for logs.
    case mediaPreparationRefused(String)
    /// Pending request queue is full. Surfaces as 429 so clients can
    /// honour a retry-after.
    case queueFull(String)
    /// Catch-all for other planner-rejected admission failures (for
    /// example a future "request_rejected: ..." path). Surfaces as
    /// 503 — the request was not run and the client may safely retry.
    case requestRejected(String)
    /// The request carried image/video media but the resolved model is not
    /// a usable vision-language model (not VLM-capable, or its container is
    /// unavailable for the non-batched vision path). A client fault that
    /// will fail identically on retry, so it surfaces as 400 — never let
    /// media silently fall through to the text-only path. `reason`, when
    /// given, is fixed policy text naming why this model's media is refused
    /// here (`MuseGlimmerVisionPolicy.Refusal`), never request content.
    case mediaUnsupportedByModel(String, reason: String? = nil)
    /// The v2 engine rejected a vision (multimodal) submission at submit
    /// time (`CBv2MultimodalError` → the canonical `multimodal_rejected:`
    /// message, see `EngineV2Translation.admissionErrorMessage`), or media
    /// preparation met a fault of the request's own media
    /// (`EngineV2VisionPrefill.clientFault(for:)`). Every such rejection is
    /// deterministic for the request/engine pairing — never transient
    /// capacity — so it surfaces as 400, not a retry signal.
    case multimodalRejected(String)
    /// The prompt plus resolved output reservation is outside this candidate's
    /// advertised context. Deterministic client fault; no request content carried.
    case advertisedContextExceeded
    /// The prompt leaves no room in the model window of a slot that holds every
    /// request to it (`EngineV2Bridge.modelWindowTokens`). Deterministic client
    /// fault; the message names the window, never request content, so a client
    /// may be shown it.
    case promptExceedsContext(String)
    /// The slot's engine cannot honor a requested output control (logprobs or
    /// a token constraint on a native-tracked engine). Deterministic for the
    /// request and slot, so 400 before any reservation; never the untyped 500
    /// that would strike the coordinator's inference-error breaker.
    case unsupportedOutputControl(String)
    /// The history has no user query its Qwen 3.5/3.6/3.8 or Bonsai 2 template
    /// accepts. Deterministic request error, before template rendering.
    case missingUserQuery
    /// An image or video sits in a message role the model's chat template does
    /// not render (it raises on it, or leaves no placeholder for it), so the
    /// model could not see that media. Deterministic for the request on every
    /// provider, so 400 — the reference server refuses the same request.
    case mediaRoleNotRendered
    /// A typed CBv2 platform/engine terminal (a monotonic deadline lease or
    /// the step watchdog) fired mid-generation. Unlike `.generationFailed`,
    /// this carries the machine-readable `cause` AND the engine-reconciled
    /// `attemptUsage` (partial generation included), so the provider can emit
    /// an `inference_error` with `terminal_cause`/`attempt_usage` and the
    /// coordinator can classify health/retry from the cause instead of parsing
    /// a string. Status is cause-derived (`mapInferenceErrorToStatus`); never
    /// 429 (a policy deadline must not be relabeled a rate limit). `message`
    /// already includes the cause for the human-readable `error` field.
    case platformTerminal(
        cause: InferenceTerminalCause, message: String, attemptUsage: UsageInfo)
    /// A cluster pair refused the request before it reached the pair: the
    /// request asks for something the loaded model on that pair can never do
    /// as asked (prompt or output over its limits, logprobs, constrained
    /// decoding). Deterministic for the request, so 400. `message` comes from
    /// the closed refusal's own template (rule and model limits only, never
    /// request content), so it may be shown to the client.
    case distributedRequestRefused(DistributedRequestRefusal, message: String)

    /// The machine-readable head of `promptExceedsContext` in a generation
    /// `.error(message)`, which `fromSchedulerMessage` reads back.
    static let promptExceedsContextPrefix = "prompt_exceeds_context"

    public var errorDescription: String? {
        switch self {
        case .modelNotLoaded(let id):
            return "Model '\(id)' is not loaded on this provider"
        case .generationFailed(let message):
            return message
        case .noModelLoadedForTokenization:
            return "No model is loaded; cannot tokenize or apply template"
        case .invalidRole(let role):
            return "Unsupported chat message role: '\(role)'"
        case .invalidToolPayload(let message, _):
            return message
        case .unsupportedReasoningEffort(let field):
            return field.refusalMessage
        case .conflictingReasoningEfforts:
            return ReasoningEffortField.conflictMessage
        case .toolChoiceViolation(let message):
            return message
        case .tokenBudgetExhausted(let message):
            return message
        case .mediaMemoryUnavailable:
            return "Media preparation is temporarily unavailable on this provider"
        case .mediaPreparationRefused(let message):
            return message
        case .queueFull(let message):
            return message
        case .requestRejected(let message):
            return message
        case .mediaUnsupportedByModel(let id, let reason):
            return
                "Model '\(id)' does not support image or video input on this provider"
                + (reason.map { ": " + $0 } ?? "")
        case .multimodalRejected(let message):
            return message
        case .advertisedContextExceeded:
            return Qwen4SupportPolicy.contextRejectionMessage
        case .promptExceedsContext(let message):
            return Self.promptExceedsContextPrefix + ": " + message
        case .unsupportedOutputControl(let message):
            return message
        case .missingUserQuery:
            return "This model requires at least one user message that is not only a tool response"
        case .mediaRoleNotRendered:
            return "An image or video is in a message this model's chat template does not place"
        case .platformTerminal(_, let message, _):
            return message
        case .distributedRequestRefused(_, let message):
            return message
        }
    }

    /// Map a generation `.error(message)` payload into a typed engine error.
    /// Recognises the structured prefixes emitted by EngineV2 translation and
    /// admission; anything else stays
    /// as ``generationFailed`` so the operator-facing message is
    /// preserved verbatim.
    ///
    /// Order matters here: "queue full" must be checked before the
    /// generic `token_budget_exhausted` prefix because the planner's
    /// queue-full rejection is reported as
    /// `token_budget_exhausted: request queue full`.
    static func fromSchedulerMessage(_ message: String) -> MultiModelBatchSchedulerEngineError {
        let lowercased = message.lowercased()
        // v2 vision submit rejections (`EngineV2Translation
        // .admissionErrorMessage` for `CBv2MultimodalError`). Checked first:
        // deterministic 400s that must never be mistaken for retryable
        // capacity by the broader substring checks below.
        if lowercased.hasPrefix(EngineV2Translation.multimodalRejectedPrefix) {
            return .multimodalRejected(message)
        }
        if let refused = EngineV2Translation.distributedRefusal(fromMessage: message) {
            return .distributedRequestRefused(refused.refusal, message: refused.message)
        }
        if message == EngineV2Translation.distributedUnavailableMessage {
            return .requestRejected("Distributed session is unavailable")
        }
        if lowercased == Qwen4SupportPolicy.contextRejectionMessage {
            return .advertisedContextExceeded
        }
        if lowercased.hasPrefix(promptExceedsContextPrefix + ":") {
            return .promptExceedsContext(String(message.dropFirst(promptExceedsContextPrefix.count + 1))
                .trimmingCharacters(in: .whitespaces))
        }
        if lowercased.hasPrefix(EngineV2Translation.unsupportedOutputControlPrefix) {
            return .unsupportedOutputControl(message)
        }
        if lowercased == "tool_constraint_impossible_state" {
            return .toolChoiceViolation(
                "inference-time tool constraint reached an impossible state")
        }
        // The bridge's duplicate-request-id guard shares the
        // `token_budget_exhausted:` prefix but is a request-shape error, NOT
        // transient capacity exhaustion: keep it off `.tokenBudgetExhausted`
        // so its diagnostic reason stays a client error.
        if lowercased.contains("duplicate request id") {
            return .requestRejected(message)
        }
        if lowercased.contains("queue full") {
            return .queueFull(message)
        }
        // The SDK's paged-pool reservation refusal (`CBv2KVError.capacityExhausted`,
        // pages that cannot be reserved now) is retryable capacity, never an
        // untyped generation failure.
        if lowercased.hasPrefix("capacityexhausted(") {
            return .tokenBudgetExhausted(message)
        }
        if lowercased.contains("token_budget_exhausted") {
            return .tokenBudgetExhausted(message)
        }
        return .generationFailed(message)
    }
}
