// Copyright © 2026 Eigen Labs.

import Foundation
import Logging
import MLXLMCommon
import MLXLMServer

/// One more try on the same Mac, with the call framed in the sampler, for an
/// Inkling 2 `auto` request whose call failed its checks before any of the
/// response left.
///
/// Such a call (a frame that does not parse, an undeclared function, arguments
/// its schema refuses) is refused as model noncompliance (422
/// `tool_noncompliance`, `InklingAutoCallCheck`), and the coordinator sends the
/// request to another Mac. With this switch on, this Mac serves it once more
/// instead: the same rendered prompt (its prefix is cached), as `tool_choice`
/// `required` over the request's declared tools, so the sampler frames the call
/// (`InklingForcedToolConstraint`). The model already chose to call; now it can
/// only write a declared function with arguments its schema takes.
///
/// The response is the retry's. Of the failed attempt only the withheld-thought
/// heartbeat, an empty delta, can have left. The usage is the retry's alone:
/// prompt, completion and cached tokens come from the retry's terminal, the
/// failed attempt's engine row is released before the retry is submitted, and
/// what it recorded on the request's usage signal is dropped
/// (`EngineV2RequestUsageSignal.discardFailedAttemptOutput`). Its tokens are not
/// billed, as when the coordinator retries on another Mac. A retry that cannot
/// start (the declared schemas have no forced framing, the failed row still
/// holds its slot after `rowReleaseBound`, the first-content deadline passed,
/// a full Mac) ends the response with the first refusal, so the coordinator
/// fails over as before; a retry that fails is refused as any request is, and
/// is never retried.
///
/// Only for an Inkling 2 `auto` request with declared tools, forced calls
/// framed (`InklingForcedToolCalls`), no `logprobs`, no media, no JSON
/// `response_format`, on one Mac's engine (not a pair or a native-tracked
/// engine) and without a loop-exit continuation. Never once an answer,
/// reasoning or a call has left.
///
/// `DARKBLOOM_INKLING_AUTO_CALL_RETRY`: off unless `1`, `on`, `true` or `yes`
/// (trimmed, any letter case). Read once per process.
enum InklingAutoCallRetry {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_CALL_RETRY"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    /// How long the retry waits for the failed attempt's row to release its slot.
    static let rowReleaseBound: Duration = .seconds(5)

    static let logger = Logger(label: "darkbloom.inkling.auto-call-retry")

    static func isEnabled(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["1", "on", "true", "yes"].contains(word)
    }

    /// Which attempt of a request the serving path prepares.
    enum Attempt: Sendable {
        /// The request as sent; the row it submits is recorded when it may be
        /// retried.
        case first(Row)
        /// The one retry: `auto` served as a framed `required` call.
        case retry
        /// Gemma 4's one resample: the request served again as sent, after a
        /// refusal for `format` or `pattern` alone (`GemmaFormatResample`).
        case resample
        /// Gemma 4's one retry with the call held to the schema of the function
        /// the refused call chose (`GemmaChosenToolRetry`).
        case retryChosen(String)
    }

    /// The attempt this task prepares; nil when the switch is off.
    @TaskLocal static var current: Attempt?

    /// A first attempt's engine row, recorded by the serving path once the row
    /// is submitted and the request may be retried.
    final class Row: @unchecked Sendable {
        private let lock = NSLock()
        private var submitted: (requestId: String, bridge: EngineV2Bridge)?

        private var resamples = false
        private var refusedOnFormatAlone = false

        func admit(requestId: String, bridge: EngineV2Bridge) {
            lock.withLock { submitted = (requestId, bridge) }
        }

        var admitted: (requestId: String, bridge: EngineV2Bridge)? {
            lock.withLock { submitted }
        }

        /// Served by Gemma 4's resample (`GemmaFormatResample`) instead of the
        /// framed retry, once admitted.
        func allowResample() {
            lock.withLock { resamples = true }
        }

        /// Forgets an earlier check's refusal: each check decides afresh, so a
        /// refusal another check swallowed (a probe) never leaves its note for
        /// a later one.
        func clearRefusal() {
            lock.withLock {
                refusedOnFormatAlone = false
                refusedFunction = nil
            }
        }

        /// `calls` of the first attempt were refused: for `format` or `pattern`
        /// alone or not, and by which one function of `allowed` when it was a
        /// single call (`ToolCallSchemaGuard.settle`,
        /// `ToolConstraintValidation.validate`); the latest refusal decides.
        func noteRefusal(of calls: [ToolCall], allowed: Set<String>, formatAlone: Bool) {
            let chosen = calls.count == 1 ? calls[0].function.name : nil
            lock.withLock {
                refusedOnFormatAlone = formatAlone
                refusedFunction = chosen.flatMap { allowed.contains($0) ? $0 : nil }
            }
        }

        /// Whether the refusal is served by the resample: admitted for one,
        /// and refused for `format` or `pattern` alone.
        var resamplesRefusal: Bool {
            lock.withLock { resamples && refusedOnFormatAlone }
        }

        /// Whether this row was admitted for the resample.
        var admittedForResample: Bool {
            lock.withLock { resamples }
        }

        private var retriesChosenTool = false
        private var refusedFunction: String?

        /// Served by Gemma 4's chosen-tool retry (`GemmaChosenToolRetry`) for a
        /// refusal the resample does not serve, once admitted.
        func allowChosenToolRetry() {
            lock.withLock { retriesChosenTool = true }
        }

        /// Whether this row was admitted for the chosen-tool retry.
        var admittedForChosenToolRetry: Bool {
            lock.withLock { retriesChosenTool }
        }

        /// The function the chosen-tool retry serves: admitted for it, one
        /// declared function's call refused, and not for `format` or `pattern`
        /// alone.
        var chosenToolRefusal: String? {
            lock.withLock { retriesChosenTool && !refusedOnFormatAlone ? refusedFunction : nil }
        }

        private var loopExit: GenerationLoopExitRecord?

        /// The request's loop exit, for a row admitted beside it
        /// (`GemmaRetryBesideLoopExit`).
        func watch(loopExit record: GenerationLoopExitRecord) {
            lock.withLock { loopExit = record }
        }

        /// Whether the loop guard asked to end this request's thought: the
        /// exit's continuation then serves the request, and its refusal is
        /// not retried on this Mac.
        var loopExitFired: Bool {
            let record = lock.withLock { loopExit }
            return record?.requested != nil
        }
    }

    /// The retry did not start; the first refusal stands.
    struct NotRetried: Error {}

    /// Whether a prepared first attempt may be retried this way.
    static func admits(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest, modelType: String?,
        logprobs: Bool, enabled: Bool = enabled, forcedCalls: Bool = InklingForcedToolCalls.enabled
    ) -> Bool {
        guard enabled, InklingForcedToolCalls.applies(modelType: modelType, enabled: forcedCalls), !logprobs,
              !MediaIngest.hasMedia(request), prepared.responseFormat == nil,
              request.responseFormat?.requiresJSONOutput != true else { return false }
        return forced(prepared) != nil
    }

    /// `prepared`, an `auto` choice with declared tools, as `required` over
    /// the same tools, with the same messages: the prompt renders as before
    /// (Inkling 2's template has no tool-choice control), and the sampler frames
    /// the call. Nil for any other choice, or when the declared schemas have no
    /// forced framing.
    static func forced(_ prepared: ToolChoicePromptPolicy.Prepared) -> ToolChoicePromptPolicy.Prepared? {
        guard prepared.mode == .auto, let tools = prepared.tools, !tools.isEmpty else { return nil }
        let grammar = prepared.checksEveryInklingCall ? InklingAutoCallCheck.grammarTools(prepared) : tools
        guard let grammar, let compiled = try? ToolConstraintSchemaCompiler.compile(
            tools: grammar, mode: .required) else { return nil }
        var forced = ToolChoicePromptPolicy.Prepared(
            messages: prepared.messages, tools: tools, mode: .required, compiledTools: compiled,
            allowsParallelCalls: prepared.allowsParallelCalls, allowedToolNames: prepared.allowedToolNames)
        forced.responseFormat = prepared.responseFormat
        forced.glmResponseFormat = prepared.glmResponseFormat
        forced.glm5PairPostValidation = prepared.glm5PairPostValidation
        forced.declaredTools = prepared.declaredTools
        forced.guardModelID = prepared.guardModelID
        forced.guardModelType = prepared.guardModelType
        forced.argumentTools = prepared.argumentTools
        forced.cutAnswersEndAtLength = prepared.cutAnswersEndAtLength
        forced.strictCallsAsGenerated = prepared.strictCallsAsGenerated
        forced.clientStreams = prepared.clientStreams
        forced.validatesAutoCallsBeforeStart = prepared.validatesAutoCallsBeforeStart
        forced.checksEveryInklingCall = prepared.checksEveryInklingCall
        return forced
    }

    /// `prepared`, an `auto` choice with declared tools, as `required` over
    /// the one declared function `name`: the same messages and declared
    /// tools, so the prompt renders exactly as before with no added
    /// instruction, and only the sampler's grammar and the allowed names
    /// narrow to `name` (`GemmaChosenToolRetry`). The grammar holds `name`'s
    /// schema as written; where it cannot, and the request's Gemma 4 checks
    /// assert formats, its widened schema (`ForcedToolWiden.widenedTools`),
    /// whose call then leaves whole and is checked against the schema as sent
    /// before anything has left (`checksForcedCallsBeforeStart`). Nil for any
    /// other choice, an undeclared `name`, or a schema neither form holds.
    static func forced(_ prepared: ToolChoicePromptPolicy.Prepared, only name: String)
        -> ToolChoicePromptPolicy.Prepared?
    {
        guard prepared.mode == .auto, let tools = prepared.tools,
              let chosen = tools.first(where: { $0.function.name == name })
        else { return nil }
        let compiled: [CompiledToolSchema]
        var widened = false
        if let asWritten = try? ToolConstraintSchemaCompiler.compile(tools: [chosen], mode: .required) {
            compiled = asWritten
        } else if prepared.assertsGemmaArgumentFormats,
                  let loosened = ForcedToolWiden.widenedTools([chosen], mode: .required) {
            compiled = loosened
            widened = true
        } else {
            return nil
        }
        var forced = ToolChoicePromptPolicy.Prepared(
            messages: prepared.messages, tools: tools, mode: .required, compiledTools: compiled,
            allowsParallelCalls: false, allowedToolNames: [name])
        forced.forcedSchemaWidened = widened
        forced.responseFormat = prepared.responseFormat
        forced.declaredTools = prepared.declaredTools
        forced.guardModelID = prepared.guardModelID
        forced.guardModelType = prepared.guardModelType
        forced.argumentTools = prepared.argumentTools
        forced.cutAnswersEndAtLength = prepared.cutAnswersEndAtLength
        forced.strictCallsAsGenerated = prepared.strictCallsAsGenerated
        forced.clientStreams = prepared.clientStreams
        forced.validatesAutoCallsBeforeStart = prepared.validatesAutoCallsBeforeStart
        forced.assertsArgumentFormats = prepared.assertsArgumentFormats
        forced.assertsGemmaArgumentFormats = prepared.assertsGemmaArgumentFormats
        return forced
    }

    /// A refused call: the model's noncompliance, which the coordinator would
    /// send to another Mac.
    static func isRetryable(_ error: Error) -> Bool {
        guard let failure = error as? MultiModelBatchSchedulerEngineError,
              case .toolChoiceViolation = failure else { return false }
        return true
    }

    /// `first`'s events and, once, when it fails as `retryable` having sent
    /// nothing but the withheld-thought heartbeat, `retry`'s after them. A retry
    /// that cannot start ends the stream with the first failure. Ending the
    /// consumer cancels whichever attempt runs.
    static func splice(
        first: AsyncThrowingStream<MLXServerGenerationEvent, Error>,
        retryable: @escaping @Sendable (Error) -> Bool,
        retry: @escaping @Sendable () async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error>
    ) -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var sentOutput = false
                do {
                    for try await event in first {
                        if event != InklingWithheldReasoningHeartbeat.event { sentOutput = true }
                        continuation.yield(event)
                    }
                    continuation.finish()
                    return
                } catch let failure {
                    guard !sentOutput, !Task.isCancelled, retryable(failure) else {
                        continuation.finish(throwing: failure)
                        return
                    }
                    let second: AsyncThrowingStream<MLXServerGenerationEvent, Error>
                    do {
                        second = try await retry()
                    } catch {
                        InklingAutoCallRetry.logger.notice(
                            "Inkling auto call retry did not start; the first refusal stands")
                        continuation.finish(throwing: failure)
                        return
                    }
                    InklingAutoCallRetry.logger.notice("Inkling auto call retried on this Mac with the call framed")
                    do {
                        for try await event in second { continuation.yield(event) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
}
