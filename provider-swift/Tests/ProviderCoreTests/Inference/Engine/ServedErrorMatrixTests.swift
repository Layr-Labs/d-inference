// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

/// The provider's half of the served error matrix (TESTAUDIT item 5). Every
/// failure a Mac reports to the coordinator becomes one closed frame
/// (`sanitizedInferenceFailure`: failure code, error reason, terminal cause).
/// The coordinator never reads the frame's text. It re-derives the HTTP status
/// from the code (`failure.SanitizeProviderError`), and routes on the code and
/// the reason. The expected OpenRouter-visible outcome of each row, read from
/// coordinator origin/dev 49a7798fd5, is in its comment;
/// `lanes/TESTAUDIT-ERROR-MATRIX.md` has the full matrix.
/// `mapInferenceErrorToStatus` is the provider's local API status, which only
/// that API serves.
@Suite("Served error matrix: the frame each failure sends the coordinator")
struct ServedErrorMatrixTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let error: any Error
        let code: InferenceFailureCode
        let reason: InferenceErrorReason?
        let cause: InferenceTerminalCause?
        let localStatus: UInt16
        var testDescription: String { name }
    }

    static let usage = UsageInfo(promptTokens: 5, completionTokens: 0)

    static let rows: [Row] = [
        // Coordinator: capacity → 503 → TransientCapacity failover; once exhausted, 429 + Retry-After.
        Row(name: "queue full", error: MultiModelBatchSchedulerEngineError.queueFull("queue full"),
            code: .capacity, reason: .queueFull, cause: nil, localStatus: 429),
        Row(name: "token budget", error: MultiModelBatchSchedulerEngineError.tokenBudgetExhausted("no room"),
            code: .capacity, reason: .tokenBudgetExhausted, cause: nil, localStatus: 503),
        // Coordinator: deadline_unreachable → one uptime-neutral 429 deadline_unreachable once no candidate is left.
        Row(name: "deadline unreachable", error: PreContentDeadlineFailure.deadlineUnreachable,
            code: .capacity, reason: .deadlineUnreachable, cause: nil, localStatus: 503),
        Row(name: "admission timeout",
            error: MultiModelBatchSchedulerEngineError.platformTerminal(
                cause: .admissionTimeout, message: "admission_timeout: x", attemptUsage: usage),
            code: .capacity, reason: .capacityTimeout, cause: .admissionTimeout, localStatus: 503),
        // Coordinator: a typed 504 stays 504 (`timeout`, counts against uptime). Health-neutral cause.
        Row(name: "safety deadline",
            error: MultiModelBatchSchedulerEngineError.platformTerminal(
                cause: .safetyDeadline, message: "safety_deadline: x", attemptUsage: usage),
            code: .generationFailure, reason: nil, cause: .safetyDeadline, localStatus: 504),
        // Coordinator: a genuine fault → failover; exhausted, 500 provider_error. After content, a 200 with an in-band error.
        Row(name: "engine failure", error: MultiModelBatchSchedulerEngineError.generationFailed("engine fault"),
            code: .generationFailure, reason: nil, cause: nil, localStatus: 500),
        // Coordinator: 499, health-neutral; the caller is gone.
        Row(name: "client cancel", error: CancellationError(),
            code: .cancelled, reason: .cancelled, cause: nil, localStatus: 499),
        // Coordinator: 400 → a terminal client error, passed through once (uptime-neutral).
        Row(name: "image to a text model", error: MultiModelBatchSchedulerEngineError.mediaUnsupportedByModel("text"),
            code: .unsupportedMedia, reason: .clientError, cause: nil, localStatus: 400),
        Row(name: "audio", error: MultiModelBatchSchedulerEngineError.multimodalRejected(
                "multimodal_rejected: input_audio is not supported"),
            code: .invalidMedia, reason: .clientError, cause: nil, localStatus: 400),
        Row(name: "negative output past the advertised context",
            error: MultiModelBatchSchedulerEngineError.advertisedContextExceeded,
            code: .invalidRequest, reason: .clientError, cause: nil, localStatus: 400),
        // Coordinator: model_unavailable keeps the supplied 404 (counts against uptime, as OpenRouter's 404 does).
        Row(name: "model not loaded", error: MultiModelBatchSchedulerEngineError.modelNotLoaded("m"),
            code: .modelUnavailable, reason: .modelLoad, cause: nil, localStatus: 404),
        // A cluster pair's prompt that fills its context: capacity / request_exceeds_context → the
        // coordinator's DeterministicUnservable → one uptime-neutral 429 `oversized_request`.
        Row(name: "pair: prompt fills the context",
            error: MultiModelBatchSchedulerEngineError.distributedRequestRefused(.contextLengthExceeded, message: "x"),
            code: .capacity, reason: .requestExceedsContext, cause: nil, localStatus: 400),
    ]

    @Test(arguments: rows)
    func eachFailureSendsItsFrame(row: Row) {
        let failure = ProviderLoop.sanitizedInferenceFailure(from: row.error, phase: .generation)
        #expect(failure.code == row.code)
        #expect(failure.errorReason == row.reason)
        #expect(failure.terminalCause == row.cause)
        #expect(ProviderLoop.mapInferenceErrorToStatus(row.error) == row.localStatus)
    }

    /// PE-1, fixed (`ContextRefusalAsPair`, `DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR`).
    /// One Mac refuses a prompt that fills its window (`promptExceedsContext`).
    /// A cluster pair refuses the same bound
    /// (`DistributedRequestRefusal.contextLengthExceeded`, documented as one
    /// Mac's code and words) as capacity / request_exceeds_context. The one-Mac
    /// frame was invalid_request / client_error, so the two reached OpenRouter
    /// differently:
    /// - pair: the coordinator classifies it DeterministicUnservable and
    ///   answers one uptime-neutral 429 `oversized_request` with Retry-After;
    /// - one Mac: a terminal client error, a 400 `invalid_request_error` whose
    ///   message is the generic "invalid inference request", with no
    ///   context_length_exceeded code.
    /// The coordinator's `fitDefaultOutputBound` documents the 429 for this
    /// refusal. 9b163d7613, which added `promptExceedsContext`, promised "the
    /// coordinator reason request_exceeds_context". The local API's 400
    /// `context_length_exceeded` is separate and stays.
    @Test func aPromptThatFillsOneMacsWindowIsReportedAsThePairReportsIt() {
        let oneMac = MultiModelBatchSchedulerEngineError.promptExceedsContext(
            DistributedRequestRefusal.contextLengthExceededMessage(contextTokens: 8192))
        let pair = MultiModelBatchSchedulerEngineError.distributedRequestRefused(.contextLengthExceeded, message: "x")
        let mine = ContextRefusalAsPair.$override.withValue(true) {
            ProviderLoop.sanitizedInferenceFailure(from: oneMac, phase: .generation)
        }
        let theirs = ProviderLoop.sanitizedInferenceFailure(from: pair, phase: .generation)
        #expect(mine.code == theirs.code && mine.code == .capacity)
        #expect(mine.errorReason == theirs.errorReason && mine.errorReason == .requestExceedsContext)
        #expect(mine.statusCode == theirs.statusCode, "the coordinator re-derives the status from the code")
        #expect(mine.refusal == theirs.refusal)
        #expect(mine.attemptUsage == theirs.attemptUsage, "no counts on either frame")
        // The local API keeps its 400.
        #expect(ProviderLoop.mapInferenceErrorToStatus(oneMac) == 400)
    }

    /// Switched off, today's frame: invalid_request / client_error, with the
    /// refusal reason a client refusal carries.
    @Test func switchedOffAPromptThatFillsOneMacsWindowIsAClientError() {
        let oneMac = MultiModelBatchSchedulerEngineError.promptExceedsContext(
            DistributedRequestRefusal.contextLengthExceededMessage(contextTokens: 8192))
        let off = ContextRefusalAsPair.$override.withValue(false) {
            ProviderLoop.sanitizedInferenceFailure(from: oneMac, phase: .generation)
        }
        #expect(off.code == .invalidRequest && off.errorReason == .clientError)
        #expect(off.refusal == .requestExceedsContext)
        #expect(ProviderLoop.mapInferenceErrorToStatus(oneMac) == 400)
    }

    /// The estimate-based refusal (a capacity rejection that names the context
    /// window, `boundedCapacityReason`) and the exact count's refusal now send
    /// the same frame; the advertised context's own guard, which on one Mac
    /// only a negative output reaches, stays a client error either way.
    @Test func theEstimatedAndTheExactRefusalAgree() {
        let estimated = ProviderLoop.sanitizedInferenceFailure(
            from: MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(
                "request exceeds the model context window"), phase: .generation)
        let exact = ContextRefusalAsPair.$override.withValue(true) {
            ProviderLoop.sanitizedInferenceFailure(
                from: MultiModelBatchSchedulerEngineError.promptExceedsContext(
                    DistributedRequestRefusal.contextLengthExceededMessage(contextTokens: 8192)),
                phase: .generation)
        }
        #expect(estimated.code == exact.code && estimated.errorReason == exact.errorReason)
        for enabled in [true, false] {
            let advertised = ContextRefusalAsPair.$override.withValue(enabled) {
                ProviderLoop.sanitizedInferenceFailure(
                    from: MultiModelBatchSchedulerEngineError.advertisedContextExceeded, phase: .generation)
            }
            #expect(advertised.code == .invalidRequest && advertised.errorReason == .clientError, "\(enabled)")
        }
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = ContextRefusalAsPair.environmentKey
        #expect(key == "DARKBLOOM_CONTEXT_REFUSAL_AS_PAIR")
        #expect(ContextRefusalAsPair.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ContextRefusalAsPair.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}
