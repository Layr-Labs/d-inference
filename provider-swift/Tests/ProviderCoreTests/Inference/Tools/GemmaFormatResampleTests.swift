// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Gemma 4's one same-Mac resample of a call refused for `format` or `pattern`
/// alone (`GemmaFormatResample`): only for a fresh draw (never greedy, never
/// seeded), only while nothing has left, the request served as sent.
@Suite("Gemma tool calls: one fresh draw after a format or pattern refusal", .serialized)
struct GemmaFormatResampleTests {
    static let resampleSwitches: Set<String> = [
        GemmaFormatResample.environmentKey, GemmaAutoCallCheck.environmentKey,
    ]

    @Test func theSwitchIsOffUnlessSetToOne() {
        if ProcessInfo.processInfo.environment[GemmaFormatResample.environmentKey] == nil {
            #expect(!GemmaFormatResample.enabled)
        }
        #expect(!InklingAutoCallRetry.isEnabled(nil))
        #expect(InklingAutoCallRetry.isEnabled(" 1 "))
    }

    /// A greedy or seeded request would draw the refused call again: skipped.
    @Test func onlyAFreshDrawIsResampled() {
        #expect(GemmaFormatResample.drawsAfresh(temperature: 1, topK: 0, seeded: false))
        #expect(GemmaFormatResample.drawsAfresh(temperature: 0.7, topK: 64, seeded: false))
        #expect(!GemmaFormatResample.drawsAfresh(temperature: 0, topK: 0, seeded: false), "greedy")
        #expect(!GemmaFormatResample.drawsAfresh(temperature: 1, topK: 1, seeded: false), "top_k 1 is greedy")
        #expect(!GemmaFormatResample.drawsAfresh(temperature: 1, topK: 0, seeded: true), "a seed repeats the draw")
    }

    /// The resample starts only within 4 seconds of the first attempt's start,
    /// so with the 5-second Gemma hold the exchange ends within 9 seconds.
    @Test func theResampleStartsOnlyInTime() {
        #expect(GemmaFormatResample.startBound == .seconds(4))
        #expect(GemmaFormatResample.startsInTime(elapsed: .milliseconds(3_999)))
        #expect(GemmaFormatResample.startsInTime(elapsed: .seconds(4)))
        #expect(!GemmaFormatResample.startsInTime(elapsed: .milliseconds(4_001)))
    }

    /// Admitted only for a Gemma 4 `auto` request whose tools have no compiled
    /// form (a `format` here), with the switches on and a fresh draw.
    @Test func admissionNeedsAnUncompiledGemmaListAndAFreshDraw() throws {
        let (prepared, request) = try GemmaToolArgumentChecksTests.prepared(
            property: GemmaToolArgumentChecksTests.dateProperty)
        #expect(InklingAutoCallRetry.forced(prepared) == nil, "a format has no compiled form")
        func admits(_ prepared: ToolChoicePromptPolicy.Prepared, modelType: String = "gemma4",
                    temperature: Float = 1, topK: Int = 0, seeded: Bool = false,
                    switches: Set<String> = GemmaFormatResampleTests.resampleSwitches) -> Bool {
            MultiModelBatchSchedulerEngine.admitsFormatResample(
                prepared: prepared, request: request, modelType: modelType, logprobs: false,
                temperature: temperature, topK: topK, seeded: seeded, switches: switches)
        }
        #expect(admits(prepared))
        #expect(admits(prepared, modelType: "gemma4_text"))
        #expect(!admits(prepared, temperature: 0))
        #expect(!admits(prepared, topK: 1))
        #expect(!admits(prepared, seeded: true))
        #expect(!admits(prepared, switches: [GemmaAutoCallCheck.environmentKey]), "the switch is off")
        #expect(!admits(prepared, switches: [GemmaFormatResample.environmentKey]), "the auto-call check is off")
        #expect(!admits(prepared, modelType: "qwen4_moe"))
        // A compilable list keeps the framed retry instead.
        let (compiled, _) = try GemmaToolArgumentChecksTests.prepared(property: #"{"type":"string"}"#)
        #expect(InklingAutoCallRetry.forced(compiled) != nil)
        #expect(!admits(compiled))
    }

    /// A first attempt's checks tell its row whether `format` / `pattern`
    /// alone refused the call; any other miss does not resample.
    @Test func theRowLearnsWhetherFormatAloneRefusedTheCall() throws {
        var (prepared, _) = try GemmaToolArgumentChecksTests.prepared(
            property: GemmaToolArgumentChecksTests.dateProperty)
        let row = InklingAutoCallRetry.Row()
        row.allowResample()
        prepared.autoCallRow = row
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: prepared, responseStarted: false)
        }
        #expect(row.resamplesRefusal, "a format miss alone")
        let missing = ToolCall(function: .init(name: "book", arguments: [:]))
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([missing], prepared: prepared, responseStarted: false)
        }
        #expect(!row.resamplesRefusal, "a missing required key is not a format miss: the latest refusal decides")
        // A pattern miss alone resamples too.
        var (patterned, _) = try GemmaToolArgumentChecksTests.prepared(
            property: GemmaToolArgumentChecksTests.lowercaseProperty)
        patterned.autoCallRow = row
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("abc1")], prepared: patterned, responseStarted: false)
        }
        #expect(row.resamplesRefusal)
        // A row not admitted for the resample learns nothing.
        let plain = InklingAutoCallRetry.Row()
        prepared.autoCallRow = plain
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: prepared, responseStarted: false)
        }
        #expect(!plain.resamplesRefusal && !plain.admittedForResample)
        // A call within its format passes and changes nothing.
        prepared.autoCallRow = row
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("2026-12-11")], prepared: prepared, responseStarted: false)
    }

    /// The resample serves the request as sent: `auto`, unframed, its call
    /// checked again before anything leaves; a first attempt carries its row.
    @Test func theResampleIsServedAsSentAndCheckedAgain() throws {
        let (_, request) = try GemmaToolArgumentChecksTests.prepared(
            property: GemmaToolArgumentChecksTests.dateProperty)
        let row = InklingAutoCallRetry.Row()
        let first = try MultiModelBatchSchedulerEngine.servingToolPolicy(
            request, modelType: "gemma4", controls: ChatTemplateControls(),
            allowInternalSchemaMetadata: true, glm5PairPostValidation: false,
            attempt: .first(row), switches: Self.resampleSwitches)
        #expect(first.autoCallRow === row)
        let resample = try MultiModelBatchSchedulerEngine.servingToolPolicy(
            request, modelType: "gemma4", controls: ChatTemplateControls(),
            allowInternalSchemaMetadata: true, glm5PairPostValidation: false,
            attempt: .resample, switches: Self.resampleSwitches)
        #expect(resample.mode == .auto && resample.compiledTools == nil, "unframed")
        #expect(resample.validatesAutoCallsBeforeStart, "checked again before anything leaves")
        #expect(resample.autoCallRow == nil, "a resample is never resampled")
        #expect(throws: (any Error).self) {
            _ = try MultiModelBatchSchedulerEngine.servingToolPolicy(
                request, modelType: "gemma4", controls: ChatTemplateControls(),
                allowInternalSchemaMetadata: true, glm5PairPostValidation: false,
                attempt: .resample, switches: [GemmaAutoCallCheck.environmentKey])
        }
    }

    static func stream(_ events: [MLXServerGenerationEvent], failing: Bool)
        -> AsyncThrowingStream<MLXServerGenerationEvent, Error>
    {
        AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            if failing {
                continuation.finish(throwing: MultiModelBatchSchedulerEngineError.toolChoiceViolation("schema"))
            } else {
                continuation.finish()
            }
        }
    }

    static func read(_ stream: AsyncThrowingStream<MLXServerGenerationEvent, Error>) async
        -> (text: String, error: (any Error)?)
    {
        var text = ""
        do {
            for try await event in stream { text += "\(event)" }
        } catch {
            return (text, error)
        }
        return (text, nil)
    }

    /// A first attempt on the coordinator path whose thought the Gemma hold
    /// keeps and whose call its check refuses (`GemmaToolReasoningHoldTests`).
    static func heldAndRefused(_ text: [String]) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        let request = try GemmaAutoCallCheckTests.request()
        let prepared = try GemmaAutoCallCheckTests.prepared(request, checked: true)
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "gemma4", streamToolCalls: true,
            gemmaAutoToolGrammar: false)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for chunk in text { upstream.continuation.yield(.chunk(chunk)) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 30, tokensPerSecond: 0,
            finishReason: nil))
        upstream.continuation.finish()
        let engine = MultiModelBatchSchedulerEngine(registryProvider: { [:] })
        return try await InklingWithheldReasoningHeartbeat.$enabled.withValue(true) {
            try engine._testMakeEventStream(
                upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
                releaseBox: OneShotRelease(release: { _ in }, modelId: request.model), toolHandler: handler,
                gemmaThoughtText: true, gemmaHoldEnabled: true)
        }
    }

    /// The client sees only the resample: run 1's thought and its refused
    /// call, held by the Gemma hold, never reach the stream.
    @Test func theClientSeesOnlyTheResample() async throws {
        let thought = ["<|channel>thought\nRUN-ONE thinks", " about the weather.<channel|>"]
        let refused = "<|tool_call>call:get_weather{days:3}<tool_call|>"
        let first = try await Self.heldAndRefused(thought + [refused])
        let spliced = InklingAutoCallRetry.splice(first: first, retryable: InklingAutoCallRetry.isRetryable) {
            Self.stream([.content("RUN-TWO thought and call")], failing: false)
        }
        let seen = await Self.read(spliced)
        #expect(seen.error == nil)
        #expect(seen.text.contains("RUN-TWO"))
        #expect(!seen.text.contains("RUN-ONE"), "run 1's thought never left")
        #expect(!seen.text.contains("get_weather"), "run 1's call never left")
    }

    /// The resample's usage is its own: what the refused attempt recorded on
    /// the request's usage signal is dropped first (the retry's shared code).
    @Test func theResamplesUsageIsItsOwn() async {
        let usage = EngineV2RequestUsageSignal()
        usage.recordToolCalls(ToolCallTally(returned: 1, breakingDeclaration: 1))
        usage.recordWithheldReasoning("RUN-ONE thought")
        await usage.awaitEarlierAttempt()
        usage.discardFailedAttemptOutput()
        #expect(usage.toolCalls == nil)
        #expect(!usage.hasWithheldReasoning)
        usage.recordToolCalls(ToolCallTally(returned: 1, breakingDeclaration: 0))
        usage.recordWithheldReasoning("RUN-TWO thought")
        #expect(usage.toolCalls == ToolCallTally(returned: 1, breakingDeclaration: 0))
        #expect(usage.withheldReasoning == "RUN-TWO thought")
    }

    /// Only a schema refusal is resampled; each check decides afresh, so a
    /// swallowed format-alone refusal leaves no note for a later one.
    @Test func onlyASchemaRefusalNotedByTheLatestCheckIsResampled() throws {
        #expect(GemmaFormatResample.isSchemaRefusal(
            MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.schemaViolation)))
        #expect(!GemmaFormatResample.isSchemaRefusal(
            MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.undeclaredNameViolation)))
        #expect(!GemmaFormatResample.isSchemaRefusal(CancellationError()))
        var (prepared, _) = try GemmaToolArgumentChecksTests.prepared(
            property: GemmaToolArgumentChecksTests.dateProperty)
        let row = InklingAutoCallRetry.Row()
        row.allowResample()
        prepared.autoCallRow = row
        _ = try? ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: prepared, responseStarted: false)
        #expect(row.resamplesRefusal)
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("2026-12-11")], prepared: prepared, responseStarted: false)
        #expect(!row.resamplesRefusal, "a later check that passes clears the note")
    }

    /// The resample starts only while its held thought has 2 seconds before
    /// the deadline release; without a deadline it always may.
    @Test func theResampleNeedsAHoldWindowBeforeTheDeadline() {
        #expect(GemmaFormatResample.minimumHoldWindow == .seconds(2))
        #expect(GemmaFormatResample.holdsInTime(remaining: nil))
        #expect(GemmaFormatResample.holdsInTime(remaining: .seconds(2)))
        #expect(!GemmaFormatResample.holdsInTime(remaining: .milliseconds(1_999)))
        #expect(!GemmaFormatResample.holdsInTime(remaining: .seconds(-1)))
    }

    /// Once anything of the first attempt left, nothing is resampled: the
    /// refusal stands, so two runs are never stitched together.
    @Test func nothingIsResampledOnceOutputLeft() async {
        let resampled = ManagedFlag()
        let spliced = InklingAutoCallRetry.splice(
            first: Self.stream([.content("RUN-ONE thought")], failing: true),
            retryable: InklingAutoCallRetry.isRetryable
        ) {
            resampled.set()
            return Self.stream([.content("RUN-TWO")], failing: false)
        }
        let seen = await Self.read(spliced)
        #expect(seen.error != nil, "the refusal stands")
        #expect(!seen.text.contains("RUN-TWO"))
        #expect(!resampled.value)
    }

    /// The second refusal ends the response: a resample is never retried.
    @Test func aSecondRefusalEndsTheResponse() async {
        let spliced = InklingAutoCallRetry.splice(
            first: Self.stream([], failing: true), retryable: InklingAutoCallRetry.isRetryable
        ) {
            Self.stream([], failing: true)
        }
        let seen = await Self.read(spliced)
        guard case .toolChoiceViolation? = seen.error as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected the second refusal, got \(String(describing: seen.error))")
            return
        }
        #expect(seen.text.isEmpty)
    }

    final class ManagedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        func set() { lock.withLock { flag = true } }
        var value: Bool { lock.withLock { flag } }
    }
}
