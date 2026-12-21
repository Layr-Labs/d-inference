import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

@Suite("Qwen JSON answer request policy")
struct QwenJSONAnswerPolicyTests {
    private typealias F = QwenAnswerFixture
    /// One handle, so its vocabulary is built once for the suite.
    private static let handle = TokenizerHandle(QwenByteTestTokenizer())

    private func make(_ request: OpenAIChatCompletionRequest, modelType: String? = "qwen3_5",
                      prompt: String = QwenByteTestTokenizer.prompt(thinking: false),
                      handle: TokenizerHandle = Self.handle, stops: Set<Int> = F.stops) throws
        -> (any CBv2TokenConstraint)? {
        try ToolConstraintFactory.make(prepared: ToolChoicePromptPolicy.prepare(request, modelType: modelType),
            request: request, tokenizer: handle, modelContext: .init(modelId: request.model, modelType: modelType),
            defaultMaxTokens: 100, stopTokenIDs: stops, nativePromptTokens: QwenByteTestTokenizer.tokens(prompt))
    }

    @Test func eligibleRequestsStartInThePromptsPhase() throws {
        for format in [F.jsonObject, F.schemaFormat(F.schema), F.schemaFormat(#"{"type":"string","enum":["<arg_key>"]}"#)] {
            for (thinking, phase) in [(false, JSONAnswerPhase.answer), (true, .reasoning)] {
                for modelType in ["qwen3_5", "qwen3_5_moe"] {
                    let constraint = try #require(try make(F.request(format: format), modelType: modelType,
                        prompt: QwenByteTestTokenizer.prompt(thinking: thinking)) as? JSONAnswerConstraint)
                    #expect(constraint.initialPhase == phase && constraint.format.family == "Qwen")
                    #expect(constraint.maxTokens == 64 && constraint.fallbackTokenID == F.imEnd)
                }
            }
        }
        // The budget is the request's, or the engine default when omitted.
        let defaulted = try F.request(format: F.jsonObject)
        var unbounded = defaulted
        unbounded.maxTokens = nil
        #expect((try make(unbounded) as? JSONAnswerConstraint)?.maxTokens == 100)
    }

    @Test func unsupportedSchemasKeepPromptOnlySteeringWithoutAnError() throws {
        let schemas = [
            "{}", #"{"description":"anything"}"#,
            #"{"anyOf":[{"type":"string"},{"type":"integer"}]}"#,
            #"{"type":"string","enum":["<think>"]}"#, #"{"type":"string","enum":["say <|im_end|>"]}"#,
            #"{"type":"number","enum":[1.5]}"#,
        ]
        for format in schemas.map(F.schemaFormat) + [#"{"type":"json_schema"}"#] {
            let request = try F.request(format: format)
            let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5")
            #expect(prepared.responseFormat == nil && prepared.messages == request.messages)
            #expect(try make(request) == nil, "\(format)")
        }
    }

    /// Rendered tools and forcing choices keep today's prompt-only path; a
    /// choice that renders no tool (`auto` or `none` without tools) is
    /// constrained like no choice (`JSONAnswerPolicy.rendersNoTools`,
    /// `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES`).
    @Test func toolsOrAToolChoiceKeepTodaysBehavior() throws {
        let promptOnly: [(String?, String?)] = [(F.tools, nil), (F.tools, #""auto""#), (F.tools, #""required""#),
            (F.tools, #"{"type":"function","function":{"name":"weather"}}"#)]
        let toolFree: [(String?, String?)] = [(nil, #""none""#), (nil, #""auto""#)]
        for (tools, choice) in promptOnly + toolFree {
            let request = try F.request(format: F.jsonObject, tools: tools, choice: choice)
            let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5")
            let unformatted = try ToolChoicePromptPolicy.prepare(
                F.request(format: #"{"type":"text"}"#, tools: tools, choice: choice), modelType: "qwen3_5")
            // No Flint-style precedence: the format changes neither tools nor choice.
            #expect(prepared.mode == unformatted.mode && prepared.tools == unformatted.tools)
            #expect(prepared.messages == unformatted.messages && prepared.responseFormat == nil)
        }
        for (tools, choice) in promptOnly {
            let request = try F.request(format: F.jsonObject, tools: tools, choice: choice)
            #expect(try make(request) == nil, "\(tools ?? "no tools") \(choice ?? "no choice")")
        }
        for (tools, choice) in toolFree {
            let request = try F.request(format: F.jsonObject, tools: tools, choice: choice)
            let constraint = try make(request) as? JSONAnswerConstraint
            #expect(constraint?.format.family == "Qwen", "\(tools ?? "no tools") \(choice ?? "no choice")")
        }
    }

    @Test func otherFamiliesFormatsAndShapesAreNotConstrained() throws {
        let request = try F.request(format: F.jsonObject)
        for type in ["qwen4_exp", "prism_hadamard_qwen35", "qwen3_vl_moe", "gemma4", "gpt_oss", "Qwen3_5",
                     " qwen3_5", nil] as [String?] {
            #expect(try make(request, modelType: type) == nil, "\(type ?? "nil")")
        }
        #expect(try make(F.request(format: #"{"type":"text"}"#)) == nil)
        #expect(try make(F.request(format: nil)) == nil)
        for parser in [nil, "none", "deepseek_r1"] as [String?] {
            #expect(try make(F.request(format: F.jsonObject, parser: parser)) == nil, "\(parser ?? "nil")")
        }
        #expect(try make(F.request(format: F.jsonObject, image: true)) == nil)
        #expect(try make(F.request(format: F.jsonObject, maxTokens: 0)) == nil)
        #expect(try make(request, prompt: "<|im_start|>assistant\n") == nil)
        let moved = QwenByteTestTokenizer.pinned.map { $0.0 == "</think>" ? ($0.0, 248_070) : $0 }
        #expect(try make(request, handle: TokenizerHandle(QwenByteTestTokenizer(markers: moved))) == nil)
        #expect(try make(request, stops: [F.endOfText]) == nil)
    }
}

/// Client view of one stream. Raw `.content` text passes the service's qwen3
/// think parser, as it does downstream of the scheduler; native `.parsed`
/// channels arrive already split.
struct QwenAnswerOutcome {
    var content = ""
    var contentDeltas: [String] = []
    var reasoning = ""
    var info: ServerGenerationInfo?
    var error: (any Error)?
    private var parser = StreamingReasoningParser(format: .qwen3)

    mutating func record(_ event: MLXServerGenerationEvent) {
        switch event {
        case .content(let text): parser.parse(text).forEach { apply($0) }
        case .parsed(let parsed): apply(parsed)
        case .info(let info): self.info = info
        case .toolCall, .toolCallDelta, .logprobs: break
        }
    }

    mutating func finish() { parser.finish().forEach { apply($0) } }

    private mutating func apply(_ parsed: ParsedReasoning) {
        if !parsed.content.isEmpty {
            content += parsed.content
            contentDeltas.append(parsed.content)
        }
        reasoning += parsed.reasoningContent ?? ""
    }
}

#if DEBUG
@Suite("Qwen JSON answer output validation")
struct QwenJSONAnswerOutputTests {
    private typealias F = QwenAnswerFixture

    private func run(_ format: String, output: [String], finish: String, prefix: String? = "<think></think>",
                     constrained: Bool = true, endsAtLength: Bool = true) async throws -> QwenAnswerOutcome {
        let request = try F.request(format: format)
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5")
        prepared.cutAnswersEndAtLength = endsAtLength
        let scheduler = MultiModelBatchSchedulerEngine(registryProvider: { [:] })
        let upstream = AsyncStream<GenerationEvent> { continuation in
            for chunk in output { continuation.yield(.chunk(chunk)) }
            continuation.yield(.info(promptTokens: 1, completionTokens: output.count, tokensPerSecond: 0,
                finishReason: finish))
            continuation.finish()
        }
        let stream = try scheduler._testMakeEventStream(upstream: upstream, cancelUpstream: {},
            prepared: prepared, releaseBox: OneShotRelease(release: { _ in }, modelId: "fixture"),
            nativeReasoningPrefix: constrained ? prefix : nil,
            answerFormat: constrained ? try F.answerFormat(format) : nil)
        var outcome = QwenAnswerOutcome()
        do {
            for try await event in stream { outcome.record(event) }
        } catch { outcome.error = error }
        outcome.finish()
        return outcome
    }

    @Test func validAnswersStreamAndSucceedInBothPhases() async throws {
        let direct = try await run(F.schemaFormat(F.schema), output: [#"{"tables_used":["a"],"#, #""count":3}"#],
            finish: "stop")
        #expect(direct.error == nil && direct.reasoning.isEmpty)
        #expect(direct.content == #"{"tables_used":["a"],"count":3}"#)
        let thought = try await run(F.jsonObject, output: ["pl", "an</think>", "\n\n{\"a\":", "1}"], finish: "stop",
            prefix: "<think>")
        #expect(thought.error == nil && thought.reasoning == "plan")
        #expect(thought.content == "\n\n{\"a\":1}")
        #expect(try await run(F.schemaFormat(#"{"type":"integer"}"#), output: ["12"], finish: "stop").error == nil)
    }

    @Test(arguments: [
        (["PRIVATE not json"], "stop"), ([#"{"tables_used":["PRIVATE"]}"#], "stop"),
        ([#"{"count":12}"#, " trailing PRIVATE"], "stop"),
    ])
    func invalidAnswersAreTyped422s(output: [String], finish: String) async throws {
        let outcome = try await run(F.schemaFormat(F.schema), output: output, finish: finish)
        let error = try #require(outcome.error as? MLXOpenAIServiceError)
        guard case .invalidResponseFormatOutput(let message) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(message.hasPrefix("Qwen ") && !message.contains("PRIVATE"), "errors never quote generated content")
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
    }

    /// The budget, not the model, ended these: a normal `length` finish with
    /// the answer as generated, including reasoning that spent the budget.
    @Test func answersCutAtTheLimitEndAsLength() async throws {
        let cut = try await run(F.schemaFormat(F.schema), output: [#"{"tables_used":["a"],"#], finish: "length")
        #expect(cut.error == nil && cut.info?.stopReason == "length")
        #expect(cut.content == #"{"tables_used":["a"],"#)
        let thinking = try await run(F.jsonObject, output: ["still thinking"], finish: "length", prefix: "<think>")
        #expect(thinking.error == nil && thinking.info?.stopReason == "length")
        #expect(thinking.reasoning == "still thinking" && thinking.content.isEmpty)
    }

    /// `DARKBLOOM_LENGTH_FINISH_AT_LIMIT=0`: each stays a typed 422.
    @Test func theSwitchOffKeepsCutAnswersTyped422s() async throws {
        let cut = try await run(F.schemaFormat(F.schema), output: [#"{"tables_used":["PRIVATE"],"#],
            finish: "length", endsAtLength: false)
        let error = try #require(cut.error as? MLXOpenAIServiceError)
        guard case .invalidResponseFormatOutput(let message) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(message == "Qwen output budget ended before the JSON value was complete")
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
        let thinking = try await run(F.jsonObject, output: ["still thinking"], finish: "length", prefix: "<think>",
            endsAtLength: false)
        #expect(thinking.reasoning == "still thinking" && thinking.content.isEmpty)
        #expect(thinking.error.map { ProviderLoop.mapInferenceErrorToStatus($0) } == 422)
    }

    @Test func unconstrainedRequestsKeepTodaysPassThrough() async throws {
        let outcome = try await run(F.schemaFormat(F.schema), output: ["prose, not JSON"], finish: "length",
            constrained: false)
        #expect(outcome.error == nil && outcome.content == "prose, not JSON")
    }
}
#endif

/// Samples a fixed script through the submitted constraint, like a model that
/// honors the masks: the script's next token when allowed, otherwise an
/// allowed stop. A stop string ends generation when the text ends with it,
/// its last token withheld as the engine's holdback does (exact for the
/// one-token stops these tests send). Records each submission.
private final class QwenScriptedEngine: CBv2Engine, @unchecked Sendable {
    private let script: [Int]
    private let lock = NSLock()
    private var requests: [CBv2Request] = []

    init(script: String) { self.script = QwenByteTestTokenizer.tokens(script) }

    var submitted: [CBv2Request] { lock.withLock { requests } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        // Mirror EngineV2's admission check: a constraint shares the request's budget.
        if let constraint = request.tokenConstraint, constraint.maxTokens != request.maxTokens {
            throw CBv2SchedulerError.tokenConstraintBudgetMismatch(
                request: request.maxTokens, constraint: constraint.maxTokens)
        }
        lock.withLock { requests.append(request) }
        var deltas: [(text: String, token: Int)] = []
        var finish = CBv2FinishReason.length
        var state = request.tokenConstraint?.initialState ?? 0
        var remaining = script.makeIterator()
        var text = ""
        while deltas.count < request.maxTokens {
            let wanted = remaining.next()
            let token: Int?
            if let constraint = request.tokenConstraint {
                let allowed = constraint.allowedTokenIDs(state: state, remainingTokens: request.maxTokens - deltas.count)
                token = wanted.flatMap { allowed.contains($0) ? $0 : nil } ?? allowed.first(where: request.stopTokens.contains)
                if let token { state = constraint.nextState(state: state, tokenID: token) ?? state }
            } else {
                token = wanted ?? request.stopTokens.min()
            }
            guard let token else { break }
            let piece = String(decoding: QwenByteTestTokenizer.piece(token), as: UTF8.self)
            text += piece
            if request.stopTokens.contains(token)
                || request.stopStrings.contains(where: { !$0.isEmpty && text.hasSuffix($0) }) {
                deltas.append(("", token))
                finish = .stop
                break
            }
            deltas.append((piece, token))
        }
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        for delta in deltas { continuation.yield(.delta(text: delta.text, tokens: [delta.token], logprobs: nil)) }
        continuation.yield(.finished(reason: finish,
            usage: CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: deltas.count)))
        continuation.finish()
        return stream
    }

    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        .init(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}
}

// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Qwen JSON answers through the scheduler and bridge", .toolCallSchemaGuardOff)
struct QwenJSONAnswerServingTests {
    private let modelID = "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp"
    private static let tokenizer = TokenizerHandle(QwenByteTestTokenizer())

    #if DEBUG
    @Test(arguments: [true, false])
    func finalSchemaMissUsesClientStreamFlag(_ stream: Bool) async throws {
        let model = "qwen3.5-35b-a3b"
        let logs = RefusalLogRecorder()
        // The grammar can widen minLength, but the SDK sees the original schema.
        let schema = #"{"type":"object","properties":{"city":{"type":"string","minLength":10}},"required":["city"]}"#
        let output = try await ScriptedCoordinatorRelay.run(modelID: model, modelType: "qwen3_5_moe",
            tokenizer: Self.tokenizer, containerTokenizer: QwenByteTestTokenizer(), eosTokenIds: QwenAnswerFixture.stops,
            requestID: "format-stop", fields: [
                #""model":"\#(model)""#, #""messages":[{"role":"user","content":"hi"}]"#,
                #""max_tokens":4096"#, #""stream":\#(stream)"#,
                #""response_format":"# + QwenAnswerFixture.schemaFormat(schema),
            ], logSink: logs.append) { continuation, _ in
                let text = #"{"city":"SF"}"#
                continuation.yield(.delta(text: text, tokens: QwenByteTestTokenizer.tokens(text), logprobs: nil))
                continuation.yield(.finished(reason: .stop, usage: .init(promptTokens: 7, completionTokens: 13)))
                continuation.finish()
            }
        let notices = logs.entries.filter { $0.message == ProviderOperationalMessage.formatMissLength.rawValue }
        #expect(notices.count == (stream ? 1 : 0))
        #expect(output.terminals.count == 1)
        if stream {
            #expect(output.sealedUsage != nil)
            #expect(output.frames.joined().contains("[DONE]"))
        } else {
            guard case .inferenceError(_, let failure, _)? = output.terminals.first else {
                Issue.record("expected a format refusal for collected Chat")
                return
            }
            #expect(failure.statusCode == 422 && failure.toolCheck == .responseFormat)
        }
    }
    #endif

    private func serve(_ engine: QwenScriptedEngine, modelType: String = "qwen3_5", fields: String) async throws
        -> QwenAnswerOutcome {
        let bridge = EngineV2Bridge(engine: engine, modelId: modelID, tokenizer: Self.tokenizer,
            eosTokenIds: [248046, 248044], defaultMaxTokens: 64, maxConcurrentRequests: 1)
        let id = modelID
        let tokenizer = Self.tokenizer
        let scheduler = MultiModelBatchSchedulerEngine(registryProvider: {
            [id: .init(tokenizer: tokenizer, modelType: modelType, engineV2Bridge: bridge)]
        })
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data("""
        {"model":"\(modelID)","messages":[{"role":"user","content":"hi"}],"reasoning_parser":"qwen3",\(fields)}
        """.utf8))
        var outcome = QwenAnswerOutcome()
        do {
            for try await event in try await scheduler.streamChatCompletion(request: request) { outcome.record(event) }
        } catch { outcome.error = error }
        outcome.finish()
        await bridge.shutdown()
        return outcome
    }

    private let schemaFormat = #""response_format":"# + QwenAnswerFixture.schemaFormat(QwenAnswerFixture.schema)

    @Test func aConstrainedAnswerStreamsAndKeepsEngineStops() async throws {
        let engine = QwenScriptedEngine(script: #"{"tables_used":["orders"],"count":12}"#)
        let outcome = try await serve(engine, fields: #""max_tokens":64,"# + schemaFormat)
        let request = try #require(engine.submitted.first)
        let constraint = try #require(request.tokenConstraint as? JSONAnswerConstraint)
        // The JSON default renders the closed block, so output starts in the answer.
        #expect(constraint.initialPhase == .answer && constraint.maxTokens == request.maxTokens)
        #expect(request.stopStrings.isEmpty && request.stopTokens.contains(248046))
        #expect(outcome.error == nil && outcome.reasoning.isEmpty)
        #expect(outcome.content == #"{"tables_used":["orders"],"count":12}"#)
        #expect(outcome.contentDeltas.count > 1, "content streams as generated")
        #expect(outcome.info?.stopReason == "stop")
    }

    /// A client stop can end the answer before its JSON value is complete, so
    /// the request keeps prompt-only steering: no grammar, the stop handed to
    /// the engine, and no check after generation. A stop that cuts the value
    /// short ends the answer with `stop` and the content before it.
    @Test func aClientStopKeepsTheAnswerPromptOnlyAndUnchecked() async throws {
        let engine = QwenScriptedEngine(script: #"{"tables_used":["orders"],"count":12}"#)
        let outcome = try await serve(engine, fields: #""max_tokens":64,"stop":[","],"# + schemaFormat)
        let request = try #require(engine.submitted.first)
        #expect(request.tokenConstraint == nil)
        #expect(request.stopStrings == [","])
        #expect(outcome.error == nil)
        #expect(outcome.content == #"{"tables_used":["orders"]"#)
        #expect(outcome.info?.stopReason == "stop")
    }

    @Test func anOmittedMaxTokensUsesTheBridgeDefaultBudget() async throws {
        // The scheduler's default (4096) differs from the bridge's (64). The
        // engine resolves an omitted max_tokens with the bridge default, so the
        // constraint must use the same budget or the engine refuses it.
        let engine = QwenScriptedEngine(script: #"{"tables_used":["orders"],"count":12}"#)
        let outcome = try await serve(engine, fields: schemaFormat)
        let request = try #require(engine.submitted.first)
        let constraint = try #require(request.tokenConstraint as? JSONAnswerConstraint)
        #expect(request.maxTokens == 64 && constraint.maxTokens == 64)
        #expect(outcome.error == nil)
        #expect(outcome.content == #"{"tables_used":["orders"],"count":12}"#)
    }

    @Test func aTruncatedAnswerStreamsThenEndsAsLength() async throws {
        let engine = QwenScriptedEngine(script: #"{"tables_used":["orders"],"count":12}"#)
        let outcome = try await serve(engine, fields: #""max_tokens":10,"# + schemaFormat)
        #expect(outcome.content == #"{"tables_u"#, "the prefix streams as generated")
        #expect(outcome.error == nil && outcome.info?.stopReason == "length")
    }

    @Test func requestedThinkingIsSplitBeforeTheAnswerIsValidated() async throws {
        // A budget the answer reserve leaves room in (reserve 1 + 200 of 400),
        // so the scripted thought runs free before its own close.
        let engine = QwenScriptedEngine(script: "plan {\"draft\":</think>\n\n{\"tables_used\":[],\"count\":0}")
        let outcome = try await serve(engine, fields: #""max_tokens":400,"reasoning":{"enabled":true},"# + schemaFormat)
        #expect((engine.submitted.first?.tokenConstraint as? JSONAnswerConstraint)?.initialPhase == .reasoning)
        #expect(outcome.error == nil)
        #expect(outcome.reasoning == "plan {\"draft\":")
        #expect(outcome.content == "\n\n{\"tables_used\":[],\"count\":0}")
    }

    @Test func aSmallThinkingBudgetClosesTheThoughtAtItsFirstToken() async throws {
        // max_tokens 64 with thinking: the reserve (1 + 64) covers the whole
        // budget, so `</think>` is the only first token and the answer is the
        // constrained JSON (`DARKBLOOM_QWEN_JSON_ANSWER_RESERVE`, D5).
        let engine = QwenScriptedEngine(script: "</think>\n\n{\"tables_used\":[],\"count\":0}")
        let outcome = try await serve(engine, fields: #""max_tokens":64,"reasoning":{"enabled":true},"# + schemaFormat)
        let constraint = try #require(engine.submitted.first?.tokenConstraint as? JSONAnswerConstraint)
        #expect(constraint.initialPhase == .reasoning && constraint.answerReserve == 65)
        #expect(constraint.allowedTokenIDs(state: constraint.initialState, remainingTokens: 64) == [248069])
        #expect(outcome.error == nil)
        #expect(outcome.reasoning == "")
        #expect(outcome.content == "\n\n{\"tables_used\":[],\"count\":0}")
    }

    @Test func aWrongKeyIsNeverEmitted() async throws {
        // The scripted model reaches for "tables" instead of "tables_used". The
        // masks admit only "_" there, so the stand-in, which follows its script
        // or stops, ends early as at its budget, with the unfinished value.
        let engine = QwenScriptedEngine(script: #"{"tables":["orders"],"count":1}"#)
        let outcome = try await serve(engine, fields: #""max_tokens":64,"# + schemaFormat)
        #expect(outcome.content == #"{"tables"#)
        #expect(outcome.error == nil && outcome.info?.stopReason == "length")
    }

    @Test func toolsAndOtherFamiliesKeepTheirUnconstrainedPaths() async throws {
        let tools = #""tools":[{"type":"function","function":{"name":"weather","parameters":{"type":"object","properties":{"city":{"type":"string"}}}}}],"#
        let withTools = QwenScriptedEngine(script: "not json")
        let outcome = try await serve(withTools, fields: #""max_tokens":64,"# + tools + schemaFormat)
        #expect(withTools.submitted.first?.tokenConstraint == nil)
        #expect(outcome.error == nil && outcome.content == "not json")
        let other = QwenScriptedEngine(script: "not json")
        _ = try await serve(other, modelType: "qwen4_exp", fields: #""max_tokens":64,"# + schemaFormat)
        #expect(other.submitted.first?.tokenConstraint == nil)
    }
}
