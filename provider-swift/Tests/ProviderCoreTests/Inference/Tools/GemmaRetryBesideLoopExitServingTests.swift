// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// One scripted Gemma 4 row per submission, in order. A row writes its pieces
/// one delta each and stops; a looping row opens its thought and repeats one
/// clause until the loop guard cancels it (a row nobody cancels ends `length`
/// after a short wait). A submission past the script writes nothing and stops.
/// The script ignores any token constraint: what counts here is which rows
/// the scheduler submits.
private final class RetryScriptEngine: CBv2Engine, @unchecked Sendable {
    enum Row: Sendable {
        case writes([String])
        case loopsInThought
    }

    private let rows: [Row]
    private let lock = NSLock()
    private var continuations: [AsyncStream<CBv2Event>.Continuation] = []
    private var submitted: [CBv2Request] = []
    private var produced: [Int] = []

    init(_ rows: [Row]) { self.rows = rows }

    var requests: [CBv2Request] { lock.withLock { submitted } }

    /// The tokens each row produced, in submission order.
    var completions: [Int] { lock.withLock { produced } }

    /// Submissions that continue a thought the loop guard ended: their prompt
    /// ends with the thought's close (`LoopExitThinkingContinuation`).
    var exitContinuations: Int {
        requests.filter { $0.promptTokens.last == GemmaAnswerFixture.thoughtClose }.count
    }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        let index = lock.withLock {
            submitted.append(request)
            continuations.append(continuation)
            produced.append(0)
            return submitted.count - 1
        }
        let tokenizer = GemmaPieceTestTokenizer()
        func emit(_ text: String) {
            let tokens = tokenizer.encode(text: text, addSpecialTokens: false)
            lock.withLock { produced[index] += tokens.count }
            continuation.yield(.delta(text: text, tokens: tokens, logprobs: nil))
        }
        let row: Row = index < rows.count ? rows[index] : .writes([])
        switch row {
        case .writes(let pieces):
            pieces.forEach(emit)
            finish(index, .stop)
        case .loopsInThought:
            emit("<|channel>")
            emit("thought\n")
            let clause = Array("Wait, the address is still unclear. ")
            for position in 0..<4_200 {
                emit(String(clause[position % clause.count]))
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                self?.finish(index, .length)
            }
        }
        return stream
    }

    private func finish(_ index: Int, _ reason: CBv2FinishReason) {
        let (continuation, prompt, completion) = lock.withLock {
            defer { continuations[index] = AsyncStream<CBv2Event>.makeStream().continuation }
            return (continuations[index], submitted[index].promptTokens.count, produced[index])
        }
        continuation.yield(.finished(
            reason: reason, usage: CBv2Usage(promptTokens: prompt, completionTokens: completion)))
        continuation.finish()
    }

    func cancel(_ id: CBv2RequestID) {
        let index = lock.withLock { submitted.lastIndex { $0.id == id } }
        if let index { finish(index, .cancelled) }
    }

    func capacity() -> CBv2CapacitySnapshot {
        .init(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }

    func shutdown() async {}
}

/// A Gemma 4 `auto` call refused before anything left, served through the
/// scheduler and the bridge (`streamChatCompletion`) on the coordinator path,
/// with the loop guard and its exit at their defaults
/// (`GemmaRetryBesideLoopExit`). Each case names its switches: the new one,
/// and the retry's own (the grammar retry is on by default; the resample and
/// the chosen-tool retry ship off). Every case that retries also logs one
/// "retried on this Mac" line under the retry's logger label: five in this
/// suite (the three kinds with the switch on, the looping resample, and the
/// control).
@Suite("Gemma same-Mac retries beside the loop exit (scheduler path)", .serialized)
struct GemmaRetryBesideLoopExitServingTests {
    private static let modelID = "gemma-4-26b-qat-4bit"
    private static let tokenizer = TokenizerHandle(GemmaPieceTestTokenizer(), toolConstraintContractVerified: true)
    /// A clean process's loop exit (the default list), whatever the runner's environment says.
    private static let defaultExit = GenerationLoopExitThinkingPolicy.setting(environment: [:])

    /// The legacy retry compiler cannot spell this format. The guarded auto
    /// grammar can; the scripted engine deliberately bypasses its masks.
    private static let messageTool = #"[{"type":"function","function":{"name":"send_message","parameters":{"type":"object","properties":{"to":{"type":"string","format":"email"},"body":{"type":"string"}},"required":["to","body"]}}}]"#
    /// The grammar retry's request: a tool that compiles as written.
    private static let weatherTool = #"[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"location":{"type":"string"},"days":{"type":"integer"}},"required":["location"],"additionalProperties":false}}}]"#
    /// The chosen-tool retry's request: `resize_image` compiles as written;
    /// `send_message`'s union does not, so the list has no compiled form.
    private static let mixedTools = #"[{"type":"function","function":{"name":"resize_image","parameters":{"type":"object","properties":{"width":{"type":"integer"},"height":{"type":"integer"}},"required":["width","height"],"additionalProperties":false}}},"#
        + #"{"type":"function","function":{"name":"send_message","parameters":{"type":"object","properties":{"to":{"anyOf":[{"type":"string","format":"email"},{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}]},"body":{"type":"string"}},"required":["to","body"]}}}]"#

    private static let refusedMessage = #"<|tool_call>call:send_message{body:<|"|>hi<|"|>,to:<|"|>not-an-address<|"|>}<tool_call|>"#
    private static let validMessage = #"<|tool_call>call:send_message{body:<|"|>hi<|"|>,to:<|"|>ann@example.com<|"|>}<tool_call|>"#
    private static let refusedWeather = #"<|tool_call>call:get_weather{days:3}<tool_call|>"#
    private static let validWeather = #"<|tool_call>call:get_weather{location:<|"|>Paris<|"|>,days:3}<tool_call|>"#
    private static let refusedResize = #"<|tool_call>call:resize_image{height:3,width:<|"|>wide<|"|>}<tool_call|>"#
    private static let validResize = #"<|tool_call>call:resize_image{height:3,width:4}<tool_call|>"#

    private static let messageCall = ToolCall(function: .init(
        name: "send_message", arguments: ["body": .string("hi"), "to": .string("ann@example.com")]))
    private static let weatherCall = ToolCall(function: .init(
        name: "get_weather", arguments: ["location": .string("Paris"), "days": .int(3)]))
    private static let resizeCall = ToolCall(function: .init(
        name: "resize_image", arguments: ["height": .int(3), "width": .int(4)]))

    private static let schemaRefusal = MultiModelBatchSchedulerEngineError.toolChoiceViolation(
        ToolNoncomplianceCheck.schemaViolation)

    /// A thought, as Gemma 4 writes it before its call with thinking on.
    private static func thought(_ text: String) -> [String] { ["<|channel>", "thought\n\(text)", "<channel|>"] }

    /// A fresh draw: temperature 1, no seed.
    private static let freshDraw = #""temperature":1"#

    private static func body(tools: String, sampling: String) -> String {
        #"{"model":""# + modelID + #"","stream":true,"# + sampling + #","max_tokens":8192,"tool_choice":"auto","#
            + #""reasoning_parser":"gemma4","reasoning":{"enabled":true},"#
            + #""messages":[{"role":"user","content":"hi"}],"tools":"# + tools + "}"
    }

    /// What the client received, by decoded fields.
    private struct Outcome: Equatable {
        var content = ""
        var reasoning = ""
        var calls: [ToolCall] = []
        var stopReason: String?
        var promptTokens: Int?
        var completionTokens: Int?
        var refusal: MultiModelBatchSchedulerEngineError?
        var otherError: String?
    }

    /// `beside`: the new switch. `resample`, `chosenTool`: those retries' own
    /// switches (both ship off); the grammar retry keeps its process value (on).
    private func serve(
        _ engine: RetryScriptEngine, tools: String, beside: Bool, resample: Bool = false, chosenTool: Bool = false,
        sampling: String = Self.freshDraw, exit: GenerationLoopExitThinkingPolicy.Setting = Self.defaultExit
    ) async throws -> Outcome {
        let bridge = EngineV2Bridge(engine: engine, modelId: Self.modelID, tokenizer: Self.tokenizer,
            eosTokenIds: [1, 50, 106], defaultMaxTokens: 64, maxConcurrentRequests: 1)
        let id = Self.modelID
        let tokenizer = Self.tokenizer
        var scheduler = MultiModelBatchSchedulerEngine(registryProvider: {
            [id: .init(tokenizer: tokenizer, modelType: "gemma4", engineV2Bridge: bridge)]
        })
        scheduler.exitThinkingSetting = exit
        let served = scheduler
        let request = try JSONDecoder().decode(
            OpenAIChatCompletionRequest.self, from: Data(Self.body(tools: tools, sampling: sampling).utf8))
        let outcome = await GemmaRetryBesideLoopExit.$enabled.withValue(beside) {
            await GemmaFormatResample.$enabled.withValue(resample) {
                await GemmaChosenToolRetry.$enabled.withValue(chosenTool) {
                    // The coordinator path: the Gemma hold keeps the thought
                    // until the call after it is checked.
                    await InklingWithheldReasoningHeartbeat.$enabled.withValue(true) {
                        await Self.consume(served, request)
                    }
                }
            }
        }
        await bridge.shutdown()
        return outcome
    }

    private static func consume(
        _ scheduler: MultiModelBatchSchedulerEngine, _ request: OpenAIChatCompletionRequest
    ) async -> Outcome {
        var outcome = Outcome()
        var parser = StreamingReasoningParser(format: .gemma4)
        func apply(_ parsed: ParsedReasoning) {
            outcome.content += parsed.content
            outcome.reasoning += parsed.reasoningContent ?? ""
        }
        do {
            for try await event in try await scheduler.streamChatCompletion(request: request) {
                switch event {
                case .content(let text): parser.parse(text).forEach(apply)
                case .parsed(let parsed): apply(parsed)
                case .info(let info):
                    outcome.stopReason = info.stopReason
                    outcome.promptTokens = info.promptTokens
                    outcome.completionTokens = info.completionTokens
                case .toolCall(let call): outcome.calls.append(call)
                case .toolCallDelta(let delta): if let call = delta.completed { outcome.calls.append(call) }
                case .logprobs: break
                }
            }
        } catch let error as MultiModelBatchSchedulerEngineError {
            outcome.refusal = error
        } catch {
            outcome.otherError = String(describing: error)
        }
        parser.finish().forEach(apply)
        return outcome
    }

    /// Nothing of the refused first attempt reached the client: not its
    /// thought, not its call.
    private static func expectNothingOfTheRefusedAttempt(_ served: Outcome) {
        #expect(!served.content.contains("first draft") && !served.reasoning.contains("first draft"))
        #expect(!served.content.contains("not-an-address") && !served.reasoning.contains("not-an-address"))
        #expect(!served.content.contains("wide") && !served.reasoning.contains("wide"))
    }

    /// The usage reported is the retry's own terminal: its prompt and its
    /// tokens, none of the refused attempt's.
    private static func expectTheRetrysOwnUsage(_ served: Outcome, _ engine: RetryScriptEngine) {
        let completions = engine.completions
        #expect(completions.count == 2 && (completions.first ?? 0) > 0)
        #expect(served.completionTokens == completions.last)
        #expect(served.promptTokens == engine.requests.last?.promptTokens.count)
    }

    // MARK: - The switch

    @Test func theSwitchIsOffUnlessSetOnOnlyForGemma4AndReachesTheLaunchdJob() {
        #expect(GemmaRetryBesideLoopExit.environmentKey == "DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(GemmaRetryBesideLoopExit.environmentKey))
        if ProcessInfo.processInfo.environment[GemmaRetryBesideLoopExit.environmentKey] == nil {
            #expect(!GemmaRetryBesideLoopExit.enabled)
        }
        for modelType in ["gemma4", "gemma4_text"] {
            #expect(GemmaRetryBesideLoopExit.applies(modelType: modelType, enabled: true), "\(modelType)")
            #expect(!GemmaRetryBesideLoopExit.applies(modelType: modelType, enabled: false), "\(modelType)")
        }
        for other in ["qwen3_5", "qwen4_moe", "gpt_oss", "diffusion_gemma", Inkling2ModelIdentity.modelType] {
            #expect(!GemmaRetryBesideLoopExit.applies(modelType: other, enabled: true), "\(other)")
        }
        #expect(!GemmaRetryBesideLoopExit.applies(modelType: nil, enabled: true))
    }

    @Test func aRowReadsWhetherTheGuardAskedForItsExit() {
        let row = InklingAutoCallRetry.Row()
        #expect(!row.loopExitFired, "no exit watched")
        let record = GenerationLoopExitRecord()
        row.watch(loopExit: record)
        #expect(!row.loopExitFired, "the guard has not asked")
        record.requestExit(GenerationLoopDetector.Detection(
            period: 36, span: 108, generatedTokens: 120, thoughtBudget: nil))
        #expect(row.loopExitFired)
    }

    // MARK: - A planted miss, each kind: one retry with the switch on, none with it off

    /// The resample's switch on; the new switch on, then off, with the schema
    /// guard off and on: either check tells the row why it refused the call.
    @Test func aFormatMissIsResampledOnceWithTheSwitchOn() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(false) { try await checkFormatResample() }
    }

    @Test
    func guardedFormatMissIsResampled() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(true) { try await checkFormatResample() }
    }

    @Test(.enabled(if: GemmaAutoToolGrammar.enabled && GemmaOrphanCallGuard.mode != .off))
    func guardedFormatMissKeepsFrameAndSchemaProtection() async throws {
        let engine = RetryScriptEngine([.writes(Self.thought("first draft") + [Self.refusedMessage])])
        let served = try await ToolCallSchemaGuard.$enabled.withValue(true) {
            try await serve(engine, tools: Self.messageTool, beside: true, resample: true)
        }
        #expect(engine.requests.first?.tokenConstraint is GemmaGuardedAutoConstraint)
        #expect(served.calls.isEmpty)
        Self.expectNothingOfTheRefusedAttempt(served)
    }

    /// A second miss ends the response with its refusal: one resample, and
    /// neither draw's thought or call leaves.
    @Test func aSecondFormatMissIsRefused() async throws {
        let engine = RetryScriptEngine([
            .writes(Self.thought("first draft") + [Self.refusedMessage]),
            .writes(Self.thought("first draft again") + [Self.refusedMessage]),
            .writes([Self.validMessage]),
        ])
        let served = try await ToolCallSchemaGuard.$enabled.withValue(true) {
            try await serve(engine, tools: Self.messageTool, beside: true, resample: true)
        }
        #expect(served.refusal == Self.schemaRefusal)
        #expect(served.calls.isEmpty)
        #expect(engine.requests.count == 2)
        Self.expectNothingOfTheRefusedAttempt(served)
    }

    private func checkFormatResample() async throws {
        let rows: [RetryScriptEngine.Row] = [
            .writes(Self.thought("first draft") + [Self.refusedMessage]),
            .writes(Self.thought("second draft") + [Self.validMessage]),
        ]
        let on = RetryScriptEngine(rows)
        let served = try await serve(on, tools: Self.messageTool, beside: true, resample: true)
        #expect(served.refusal == nil && served.otherError == nil)
        #expect(served.calls == [Self.messageCall])
        #expect(on.requests.count == 2, "the first attempt and one resample")
        if ToolCallSchemaGuard.isEnabled {
            #expect(on.requests.last?.tokenConstraint is GemmaGuardedAutoConstraint)
        } else if GemmaOrphanCallGuard.mode != .off {
            #expect(on.requests.last?.tokenConstraint is GemmaOrphanCallGuardConstraint)
        } else {
            #expect(on.requests.last?.tokenConstraint == nil)
        }
        #expect(on.exitContinuations == 0, "one splice: the retry's")
        Self.expectNothingOfTheRefusedAttempt(served)
        Self.expectTheRetrysOwnUsage(served, on)

        let off = RetryScriptEngine(rows)
        let today = try await serve(off, tools: Self.messageTool, beside: false, resample: true)
        #expect(today.refusal == Self.schemaRefusal)
        #expect(today.calls.isEmpty)
        #expect(off.requests.count == 1, "without the switch the loop exit keeps the retry from starting")
    }

    /// The grammar retry's own switch at its process value (on by default);
    /// the new switch on, then off.
    @Test func aBreakingCallIsRetriedUnderTheGrammarOnceWithTheSwitchOn() async throws {
        let rows: [RetryScriptEngine.Row] = [
            .writes(Self.thought("first draft") + [Self.refusedWeather]),
            .writes([Self.validWeather]),
        ]
        let on = RetryScriptEngine(rows)
        let served = try await serve(on, tools: Self.weatherTool, beside: true)
        #expect(served.refusal == nil && served.otherError == nil)
        #expect(served.calls == [Self.weatherCall])
        #expect(on.requests.count == 2, "the first attempt and one grammar retry")
        #expect(on.requests.last?.tokenConstraint != nil, "the retry's call is held by the grammar")
        #expect(on.exitContinuations == 0, "one splice: the retry's")
        Self.expectNothingOfTheRefusedAttempt(served)
        Self.expectTheRetrysOwnUsage(served, on)

        let off = RetryScriptEngine(rows)
        let today = try await serve(off, tools: Self.weatherTool, beside: false)
        #expect(today.refusal == Self.schemaRefusal)
        #expect(off.requests.count == 1)
    }

    /// The chosen-tool retry's switch on; the new switch on, then off.
    @Test func aRefusedCallIsRetriedOnTheFunctionItChoseOnceWithTheSwitchOn() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(false) { try await checkChosenRetry() }
    }

    @Test
    func guardedChosenToolIsRetried() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(true) { try await checkChosenRetry() }
    }

    private func checkChosenRetry() async throws {
        let rows: [RetryScriptEngine.Row] = [
            .writes(Self.thought("first draft") + [Self.refusedResize]),
            .writes([Self.validResize]),
        ]
        let on = RetryScriptEngine(rows)
        let served = try await serve(on, tools: Self.mixedTools, beside: true, chosenTool: true)
        #expect(served.refusal == nil && served.otherError == nil)
        #expect(served.calls == [Self.resizeCall])
        #expect(on.requests.count == 2, "the first attempt and one chosen-tool retry")
        #expect(on.requests.last?.tokenConstraint != nil, "the retry's call is held to the chosen function")
        #expect(on.exitContinuations == 0, "one splice: the retry's")
        Self.expectNothingOfTheRefusedAttempt(served)
        Self.expectTheRetrysOwnUsage(served, on)

        let off = RetryScriptEngine(rows)
        let today = try await serve(off, tools: Self.mixedTools, beside: false, chosenTool: true)
        #expect(today.refusal == Self.schemaRefusal)
        #expect(off.requests.count == 1)
    }

    /// The new switch on, the resample's switch on: a seeded or greedy request
    /// is never resampled (a new draw would repeat the refused one).
    @Test(arguments: [#""temperature":1,"seed":7"#, #""temperature":0"#])
    func aSeededOrGreedyFormatMissIsNotResampled(sampling: String) async throws {
        let engine = RetryScriptEngine([
            .writes(Self.thought("first draft") + [Self.refusedMessage]),
            .writes(Self.thought("second draft") + [Self.validMessage]),
        ])
        let served = try await serve(engine, tools: Self.messageTool, beside: true, resample: true, sampling: sampling)
        #expect(served.refusal == Self.schemaRefusal, "\(sampling)")
        #expect(engine.requests.count == 1, "no resample: \(sampling)")
    }

    /// The new switch on, each retry's own switch off: the new switch alone
    /// starts no retry that ships off.
    @Test func theNewSwitchAloneStartsNoRetryThatShipsOff() async throws {
        let message = RetryScriptEngine([
            .writes(Self.thought("first draft") + [Self.refusedMessage]),
            .writes(Self.thought("second draft") + [Self.validMessage]),
        ])
        let resampleOff = try await serve(message, tools: Self.messageTool, beside: true)
        #expect(resampleOff.refusal == Self.schemaRefusal)
        #expect(message.requests.count == 1, "the resample's own switch is off")

        let resize = RetryScriptEngine([
            .writes(Self.thought("first draft") + [Self.refusedResize]),
            .writes([Self.validResize]),
        ])
        let chosenOff = try await serve(resize, tools: Self.mixedTools, beside: true)
        #expect(chosenOff.refusal == Self.schemaRefusal)
        #expect(resize.requests.count == 1, "the chosen-tool retry's own switch is off")
    }

    /// The new switch on, the resample's switch on: the resample runs without
    /// a loop exit of its own, so a loop in its thought ends as `length` and
    /// no continuation joins the retry.
    @Test func aResampleThatLoopsEndsAsLengthWithNoExitOfItsOwn() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(false) { try await checkLoopingResample() }
    }

    @Test
    func guardedResampleLoopEndsAsLength() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(true) { try await checkLoopingResample() }
    }

    private func checkLoopingResample() async throws {
        // The third row would answer a continuation: one here would show.
        let engine = RetryScriptEngine([
            .writes(Self.thought("first draft") + [Self.refusedMessage]),
            .loopsInThought,
            .writes([Self.validMessage]),
        ])
        let served = try await serve(engine, tools: Self.messageTool, beside: true, resample: true)
        #expect(served.refusal == nil && served.otherError == nil)
        #expect(served.calls.isEmpty)
        #expect(served.stopReason == "length")
        #expect(engine.requests.count == 2, "the first attempt and one resample, no continuation")
        #expect(engine.exitContinuations == 0)
    }

    // MARK: - The control: today's code retries once the loop exit is off

    /// The planted miss is retryable and the retry path works without the
    /// switch once the loop exit is off: the exit's admission term alone
    /// keeps today's retries from starting.
    @Test func withTheLoopExitOffTodaysResampleRunsWithoutTheSwitch() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(false) { try await checkResampleWithoutExit() }
    }

    @Test
    func guardedResampleWithoutExit() async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(true) { try await checkResampleWithoutExit() }
    }

    private func checkResampleWithoutExit() async throws {
        let engine = RetryScriptEngine([
            .writes(Self.thought("first draft") + [Self.refusedMessage]),
            .writes(Self.thought("second draft") + [Self.validMessage]),
        ])
        let served = try await serve(engine, tools: Self.messageTool, beside: false, resample: true, exit: .off)
        #expect(served.refusal == nil && served.otherError == nil)
        #expect(served.calls == [Self.messageCall])
        #expect(engine.requests.count == 2)
    }

    // MARK: - The loop exit fired first: its continuation owns the request

    @Test func aRefusalAfterTheLoopExitFiredIsNotRetriedAndEndsAsToday() async throws {
        // The third row would serve a retry a valid call: a retry here would show.
        let rows: [RetryScriptEngine.Row] = [
            .loopsInThought, .writes([Self.refusedMessage]), .writes([Self.validMessage]),
        ]
        var endings: [Outcome] = []
        for beside in [false, true] {
            let engine = RetryScriptEngine(rows)
            let served = try await serve(engine, tools: Self.messageTool, beside: beside, resample: true)
            #expect(served.refusal == Self.schemaRefusal, "beside the exit: \(beside)")
            #expect(served.calls.isEmpty, "beside the exit: \(beside)")
            #expect(engine.requests.count == 2, "the row and its exit's continuation, no retry (beside: \(beside))")
            #expect(engine.exitContinuations == 1, "beside the exit: \(beside)")
            endings.append(served)
        }
        #expect(endings.first == endings.last, "the same ending with the switch off and on")
    }

    // MARK: - The first attempt is served as today with the switch on

    @Test(arguments: [false, true])
    func theFirstAttemptIsServedAsTodayWithTheSwitchOn(loops: Bool) async throws {
        let rows: [RetryScriptEngine.Row] = loops
            ? [.loopsInThought, .writes([Self.validMessage])]
            : [.writes(Self.thought("plan") + [Self.validMessage])]
        var outcomes: [Outcome] = []
        var submissions: [Int] = []
        for beside in [false, true] {
            let engine = RetryScriptEngine(rows)
            outcomes.append(try await serve(engine, tools: Self.messageTool, beside: beside, resample: true))
            submissions.append(engine.requests.count)
        }
        #expect(outcomes.first == outcomes.last, "decoded fields equal with the switch off and on")
        #expect(submissions == [rows.count, rows.count])
        #expect(outcomes.last?.calls == [Self.messageCall])
        #expect(outcomes.last?.refusal == nil && outcomes.last?.otherError == nil)
    }
}
