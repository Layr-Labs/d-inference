import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// An answer the engine cut at the token limit ends as a normal `length`
/// completion, as generated (`TokenLimitCutPolicy`). A streamed response that
/// has started returns a `strict` call that fails its check as generated
/// (`StrictToolCallPolicy`). Each has a kill switch that reaches launchd.
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Answers cut at the token limit and strict calls after the response started", .toolCallSchemaGuardOff)
struct ToolOutputLeniencyTests {
    private typealias Value = MLXLMCommon.JSONValue

    // MARK: - Switches

    @Test(arguments: [TokenLimitCutPolicy.environmentKey, StrictToolCallPolicy.environmentKey,
                      FailedStreamedCallPolicy.environmentKey, TokenLimitCutPolicy.cutFramesEnvironmentKey])
    func eachSwitchIsOnUnlessTurnedOffAndReachesTheProviderJob(key: String) {
        func enabled(_ environment: [String: String]) -> Bool {
            switch key {
            case TokenLimitCutPolicy.environmentKey: TokenLimitCutPolicy.enabled(environment: environment)
            case TokenLimitCutPolicy.cutFramesEnvironmentKey:
                TokenLimitCutPolicy.cutFramesEnabled(environment: environment)
            case StrictToolCallPolicy.environmentKey: StrictToolCallPolicy.enabled(environment: environment)
            default: FailedStreamedCallPolicy.enabled(environment: environment)
            }
        }
        #expect(enabled([:]) && enabled([key: "1"]) && enabled([key: "on"]))
        for off in ["0", "off", "false", "no", " OFF "] { #expect(!enabled([key: off]), "\(off)") }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0", "UNRELATED": "x"]) == [key: "0"])
    }

    @Test func switchNames() {
        #expect(TokenLimitCutPolicy.environmentKey == "DARKBLOOM_LENGTH_FINISH_AT_LIMIT")
        #expect(StrictToolCallPolicy.environmentKey == "DARKBLOOM_STRICT_CALLS_AS_GENERATED")
        #expect(FailedStreamedCallPolicy.environmentKey == "DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS")
        #expect(TokenLimitCutPolicy.cutFramesEnvironmentKey == "DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS")
    }

    /// `DARKBLOOM_LENGTH_FINISH_WITH_CALLS`: an on word sets it on, an off
    /// word off; unset or any other value leaves the default; it reaches the
    /// provider job.
    @Test func theLengthWithCallsSwitchReadsItsWordsAndReachesTheProviderJob() {
        let key = LengthFinishWithCallsPolicy.environmentKey
        #expect(key == "DARKBLOOM_LENGTH_FINISH_WITH_CALLS")
        #expect(LengthFinishWithCallsPolicy.setting(environment: [:]) == nil)
        for on in ["1", "on", "true", "yes", " ON "] {
            #expect(LengthFinishWithCallsPolicy.setting(environment: [key: on]) == true, "\(on)")
        }
        for off in ["0", "off", "false", "no", " Off "] {
            #expect(LengthFinishWithCallsPolicy.setting(environment: [key: off]) == false, "\(off)")
        }
        for other in ["", "2", "maybe"] {
            #expect(LengthFinishWithCallsPolicy.setting(environment: [key: other]) == nil, "\(other)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0", "UNRELATED": "x"]) == [key: "0"])
    }

    /// An explicit value wins: unset, an Inkling 2 `auto` request with
    /// declared tools keeps `length` and any other keeps today's label; `1` or
    /// `0` wins either way.
    @Test func theDefaultIsOnForInklingAutoToolRequestsAndAnExplicitValueWins() {
        let rows: [(setting: Bool?, inklingAutoTools: Bool, keepsLength: Bool)] = [
            (nil, true, true), (nil, false, false), (true, true, true), (true, false, true),
            (false, true, false), (false, false, false),
        ]
        for row in rows {
            #expect(LengthFinishWithCallsPolicy.keepsLength(inklingAutoTools: row.inklingAutoTools, setting: row.setting)
                == row.keepsLength, "\(String(describing: row.setting)), \(row.inklingAutoTools)")
        }
    }

    /// An inbound request of `modelType` with `write_file` declared (or no
    /// tools) and the given raw `tool_choice` (or none).
    private static func lengthPrepared(modelType: String?, choice: String?, withTools: Bool = true) throws
        -> ToolChoicePromptPolicy.Prepared
    {
        let body = #"{"model":"m","messages":[{"role":"user","content":"Write it."}]"#
            + (withTools ? #","tools":"# + tools(strict: false) : "")
            + (choice.map { #","tool_choice":"# + $0 } ?? "") + "}"
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
        return try ToolChoicePromptPolicy.prepare(inbound.request, modelType: modelType)
    }

    /// The default applies to every Inkling 2 or Gemma 4 request with declared
    /// tools and `tool_choice` `auto`, whether or not the `auto` tool grammar
    /// holds its calls. The grammar's switch is off by default, so the
    /// grammar-off path is the main case. Other models, other choices and
    /// requests without tools keep today's label unless a word is set.
    @Test func theDefaultAppliesToInklingAutoToolRequestsWhateverTheGrammar() throws {
        let named = #"{"type":"function","function":{"name":"write_file"}}"#
        let rows: [(modelType: String?, choice: String?, withTools: Bool, applies: Bool)] = [
            ("inkling2_loop", nil, true, true), ("inkling2_loop", #""auto""#, true, true),
            ("inkling2_loop", #""required""#, true, false), ("inkling2_loop", named, true, false),
            ("inkling2_loop", #""none""#, true, false), ("inkling2_loop", nil, false, false),
            ("gemma4", nil, true, true), ("gemma4", #""auto""#, true, true), ("gemma4_text", #""auto""#, true, true),
            ("gemma4", #""required""#, true, false), ("gemma4", named, true, false),
            ("gemma4", #""none""#, true, false), ("gemma4", nil, false, false),
            ("diffusion_gemma", #""auto""#, true, false),
            ("qwen3_5", #""auto""#, true, false), (nil, #""auto""#, true, false),
        ]
        for row in rows {
            let prepared = try Self.lengthPrepared(modelType: row.modelType, choice: row.choice, withTools: row.withTools)
            let label = "\(String(describing: row.modelType)), \(String(describing: row.choice)), tools \(row.withTools)"
            // With Gemma 4's own switch on; off, see the test below.
            #expect(LengthFinishWithCallsPolicy.appliesByDefault(prepared: prepared, modelType: row.modelType, gemma: true)
                == row.applies, "\(label)")
            #expect(prepared.keepingLength(inklingAutoTools: row.applies, setting: nil).lengthFinishWithCalls
                == row.applies, "\(label)")
            #expect(prepared.keepingLength(inklingAutoTools: row.applies, setting: true).lengthFinishWithCalls, "\(label)")
            #expect(!prepared.keepingLength(inklingAutoTools: row.applies, setting: false).lengthFinishWithCalls, "\(label)")
        }
        let inkling = try Self.lengthPrepared(modelType: "inkling2_loop", choice: #""auto""#)
        #expect(!InklingAutoToolGrammar.isCandidate(prepared: inkling, modelType: "inkling2_loop", enabled: false))
        #expect(LengthFinishWithCallsPolicy.appliesByDefault(prepared: inkling, modelType: "inkling2_loop"))
    }

    /// Gemma 4 joins the default only with its own switch, which is off
    /// unless set; Inkling 2's default does not depend on it.
    @Test func gemmaJoinsTheDefaultOnlyWithItsOwnSwitch() throws {
        #expect(LengthFinishWithCallsPolicy.gemmaEnvironmentKey == "DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS")
        if ProcessInfo.processInfo.environment[LengthFinishWithCallsPolicy.gemmaEnvironmentKey] == nil {
            #expect(!LengthFinishWithCallsPolicy.gemmaEnabled, "off unless set")
        }
        let gemma = try Self.lengthPrepared(modelType: "gemma4", choice: #""auto""#)
        let inkling = try Self.lengthPrepared(modelType: "inkling2_loop", choice: #""auto""#)
        #expect(!LengthFinishWithCallsPolicy.appliesByDefault(prepared: gemma, modelType: "gemma4", gemma: false))
        #expect(!LengthFinishWithCallsPolicy.appliesByDefault(prepared: gemma, modelType: "gemma4_text", gemma: false))
        #expect(LengthFinishWithCallsPolicy.appliesByDefault(prepared: gemma, modelType: "gemma4", gemma: true))
        #expect(LengthFinishWithCallsPolicy.appliesByDefault(prepared: inkling, modelType: "inkling2_loop", gemma: false))
        #expect(LengthFinishWithCallsPolicy.appliesByDefault(prepared: inkling, modelType: "inkling2_loop", gemma: true))
        LengthFinishWithCallsPolicy.$gemmaEnabled.withValue(true) {
            #expect(LengthFinishWithCallsPolicy.appliesByDefault(prepared: gemma, modelType: "gemma4"))
        }
        LengthFinishWithCallsPolicy.$gemmaEnabled.withValue(false) {
            #expect(!LengthFinishWithCallsPolicy.appliesByDefault(prepared: gemma, modelType: "gemma4"))
        }
    }

    /// The coordinator path serves every request as a stream, so whether the
    /// client streams is read from the body.
    @Test func theClientsStreamFlagComesFromTheBody() {
        func controls(_ fields: String) -> ChatTemplateControls {
            ProviderLoop.extractChatTemplateControls(from: Data(
                (#"{"model":"m","messages":[{"role":"user","content":"q"}]"# + fields + "}").utf8))
        }
        #expect(controls(#","stream":true"#).clientStreams == true)
        #expect(controls(#","stream":false"#).clientStreams == false)
        #expect(controls("").clientStreams == false)
        #expect(ChatTemplateControls().clientStreams == nil)
    }

    // MARK: - Strict calls: the call-set check

    private static func tools(strict: Bool) -> String {
        #"[{"type":"function","function":{"name":"write_file","# + (strict ? #""strict":true,"# : "")
            + #""parameters":{"type":"object","properties":{"path":{"type":"string"},"#
            + #""content":{"type":"string"}},"required":["path","content"]}}}]"#
    }

    /// The production ingress, with the strict switch as the serving path sets it.
    private static func prepared(_ fields: String = "", asGenerated: Bool = true) throws
        -> ToolChoicePromptPolicy.Prepared
    {
        let body = #"{"model":"m","messages":[{"role":"user","content":"Write it."}],"stream":true,"tools":"#
            + tools(strict: true) + fields + "}"
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(inbound.request, modelType: "qwen3_5")
        prepared.declaredTools = inbound.extensions.templateControls.declaredTools
        prepared.strictCallsAsGenerated = asGenerated
        return prepared
    }

    private static func call(_ arguments: [String: Value], name: String = "write_file") -> ToolCall {
        ToolCall(function: .init(name: name, arguments: arguments))
    }

    private static func check(_ body: () throws -> Void) -> ToolNoncomplianceCheck? {
        do {
            try body()
            return nil
        } catch {
            return classifyToolNoncomplianceCheck(error) ?? .other
        }
    }

    private static let missingContent = call(["path": .string("a.py")])
    private static let undeclared = call(["path": .string("/")], name: "delete_everything")

    @Test func aStrictCallLeavesAsGeneratedOnlyOnceTheResponseStarted() throws {
        let streamed = try Self.prepared()
        try ToolConstraintValidation.validate([Self.missingContent], prepared: streamed, responseStarted: true)
        try ToolConstraintValidation.validate([Self.undeclared], prepared: streamed, responseStarted: true)
        // Before anything left, the refusal is a status the router can still fail over on.
        #expect(Self.check {
            try ToolConstraintValidation.validate([Self.missingContent], prepared: streamed)
        } == .schema)
        #expect(Self.check {
            try ToolConstraintValidation.validate([Self.undeclared], prepared: streamed)
        } == .undeclaredName)
        // A client that does not stream, or the switch off.
        let refusing = try Self.prepared(asGenerated: false)
        #expect(Self.check {
            try ToolConstraintValidation.validate([Self.missingContent], prepared: refusing, responseStarted: true)
        } == .schema)
    }

    @Test func forcedChoicesAndTheCallLimitStayValidated() throws {
        for choice in [#""required""#, #"{"type":"function","function":{"name":"write_file"}}"#] {
            let forced = try Self.prepared(#","tool_choice":"# + choice)
            #expect(Self.check {
                try ToolConstraintValidation.validate([Self.missingContent], prepared: forced, responseStarted: true)
            } == .schema, "\(choice)")
        }
        let single = try Self.prepared(#","parallel_tool_calls":false"#)
        let whole = Self.call(["path": .string("a.py"), "content": .string("x")])
        #expect(Self.check {
            try ToolConstraintValidation.validate([whole, whole], prepared: single, responseStarted: true)
        } == .parallel)
    }

    // MARK: - Qwen through the service

    /// A Qwen chat stream: the generated text one character at a time (or in
    /// one chunk), then the engine's finish. Frames sent before any error, and the error.
    /// `clientStreams: false`: a client that does not stream, which keeps a
    /// forced call withheld until the end (`ToolStreamPreparation`).
    private static func serveQwen(
        _ text: String, finish: String, strict: Bool = true, choice: OpenAIToolChoice? = nil, parallel: Bool? = nil,
        reasoning: Bool = true, oneChunk: Bool = false, clientStreams: Bool = true,
        engine: (inout LenientRoutedEngine) -> Void = { _ in }
    ) async throws -> (chunks: [ProviderLoop.StreamChunkExtract], error: Error?) {
        var request = OpenAIChatCompletionRequest(
            model: "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp", messages: [.init(role: .user, content: .text("Write it."))],
            tools: try JSONDecoder().decode([OpenAITool].self, from: Data(tools(strict: strict).utf8)),
            toolChoice: choice, parallelToolCalls: parallel, stream: clientStreams,
            streamOptions: .init(includeUsage: true))
        if reasoning { request.reasoningParser = .qwen3 }
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for chunk in oneChunk ? [text] : text.map(String.init) { upstream.continuation.yield(.chunk(chunk)) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 30, tokensPerSecond: 0,
            finishReason: finish))
        upstream.continuation.finish()
        var routed = LenientRoutedEngine(upstream: upstream.stream, reasoningPrefix: reasoning ? "<think>" : nil)
        engine(&routed)
        var frames: [String] = []
        do {
            for try await frame in try await MLXOpenAIService(engine: routed).streamChatCompletionFrames(
                request: request)
            {
                frames.append(frame)
            }
        } catch {
            return (frames.compactMap(ProviderLoop.parseStreamChunk), error)
        }
        return (frames.compactMap(ProviderLoop.parseStreamChunk), nil)
    }

    private static func streamedCall(_ chunks: [ProviderLoop.StreamChunkExtract]) -> (name: String?, arguments: String) {
        let deltas = chunks.flatMap { $0.toolCallsDelta ?? [] }
        return (deltas.compactMap { $0.function?.name }.first, deltas.compactMap { $0.function?.arguments }.joined())
    }

    private static let thought = "Need it.</think>\n\n"
    private static let pathOnly = "<tool_call>\n<function=write_file>\n<parameter=path>\nfib.py\n</parameter>\n"
    private static let pathOnlyCall = pathOnly + "</function>\n</tool_call>"
    /// Cut before its end tag: the end-of-generation parse completes the call
    /// without the required `content`.
    private static let pathOnlyUnclosed = pathOnly + "</function>\n"

    @Test func aStrictCallFailingItsCheckLeavesAsGeneratedOnceTheResponseStarted() async throws {
        let served = try await Self.serveQwen(Self.thought + Self.pathOnlyCall, finish: "stop")
        #expect(served.error == nil, "\(String(describing: served.error))")
        let call = Self.streamedCall(served.chunks)
        #expect(call.name == "write_file")
        #expect(try JSONDecoder().decode([String: Value].self, from: Data(call.arguments.utf8))
            == ["path": .string("fib.py")])
        #expect(served.chunks.contains { $0.finishReason == "tool_calls" })
    }

    /// Nothing left before the call failed its check: still refused, so the
    /// router can fail over. The switch off refuses after the start too.
    @Test func aStrictCallIsRefusedBeforeAnythingLeftOrWithTheSwitchOff() async throws {
        let first = try await Self.serveQwen(Self.pathOnlyCall, finish: "stop", reasoning: false, oneChunk: true)
        #expect(classifyToolNoncomplianceCheck(try #require(first.error)) == .schema)
        #expect(first.chunks.allSatisfy { $0.toolCallsDelta == nil })
        let off = try await Self.serveQwen(Self.thought + Self.pathOnlyCall, finish: "stop") {
            $0.strictCallsAsGenerated = false
        }
        #expect(classifyToolNoncomplianceCheck(try #require(off.error)) == .schema)
        #expect(!off.chunks.contains { $0.finishReason != nil })
    }

    /// Calls withheld until the end (no streamed fragments) follow the same rule.
    @Test func aWithheldStrictCallLeavesAsGeneratedOnceReasoningLeft() async throws {
        let served = try await Self.serveQwen(Self.thought + Self.pathOnlyCall, finish: "stop") {
            $0.streamToolCalls = false
        }
        #expect(served.error == nil, "\(String(describing: served.error))")
        #expect(Self.streamedCall(served.chunks).name == "write_file")
        #expect(served.chunks.contains { $0.finishReason == "tool_calls" })
    }

    /// The budget ended the call inside its arguments (before `</function>`):
    /// its fragments as generated, the call left open, and the stream ends
    /// `length` with usage, as an OpenAI stream does.
    @Test(arguments: [true, false])
    func aCallCutAtTheLimitEndsAsLength(strict: Bool) async throws {
        let served = try await Self.serveQwen(Self.thought + Self.pathOnly, finish: "length",
            strict: strict)
        #expect(served.error == nil, "\(String(describing: served.error))")
        let call = Self.streamedCall(served.chunks)
        #expect(call.name == "write_file")
        // Fragments stop where generation did: the provider closes nothing, so
        // a client cannot parse (and run) a call the limit cut.
        #expect((try? JSONDecoder().decode([String: Value].self, from: Data(call.arguments.utf8))) == nil)
        #expect(try JSONDecoder().decode([String: Value].self, from: Data((call.arguments + "}").utf8))
            == ["path": .string("fib.py")])
        #expect(served.chunks.compactMap(\.finishReason) == ["length"])
        #expect(served.chunks.contains { $0.usage?.completionTokens == 30 })
        // `DARKBLOOM_LENGTH_FINISH_AT_LIMIT=0`: the call is held to the
        // declarations and refused, as before.
        let off = try await Self.serveQwen(Self.thought + Self.pathOnlyUnclosed, finish: "length", strict: strict) {
            $0.cutAnswersEndAtLength = false
        }
        #expect(classifyToolNoncomplianceCheck(try #require(off.error)) == .schema)
        // A frame the parse cannot complete already stopped quietly.
        let unterminated = try await Self.serveQwen(Self.thought + Self.pathOnly, finish: "length", strict: strict)
        #expect(unterminated.error == nil && unterminated.chunks.compactMap(\.finishReason) == ["length"])
    }

    /// The limit cut inside a string value: the fragments stop with what was
    /// generated, the value and the object left unclosed, and the call open.
    @Test func aCallCutInsideAStringValueStaysOpenAndUnclosed() async throws {
        let served = try await Self.serveQwen(Self.thought + Self.pathOnly + "<parameter=content>\nprint(1",
            finish: "length")
        #expect(served.error == nil, "\(String(describing: served.error))")
        let call = Self.streamedCall(served.chunks)
        #expect(call.name == "write_file")
        #expect((try? JSONDecoder().decode([String: Value].self, from: Data(call.arguments.utf8))) == nil)
        #expect(call.arguments.hasSuffix(#""content":"print(1"#), "\(call.arguments)")
        #expect(served.chunks.compactMap(\.finishReason) == ["length"])
    }

    /// A forced call the budget cut: none parsed (the required call it
    /// prevented), or one the parse completed without `content`. Withheld (a
    /// client that does not stream) nothing of it leaves; streamed, the
    /// fragments that left stop there and the call stays open. Either way the
    /// response ends `length`, or is refused with the switch off.
    @Test(arguments: [pathOnly, pathOnlyUnclosed], [false, true])
    func aForcedCallCutAtTheLimitEndsAsLength(text: String, clientStreams: Bool) async throws {
        let served = try await Self.serveQwen(text, finish: "length", choice: .mode(.required), reasoning: false,
            clientStreams: clientStreams)
        #expect(served.error == nil, "\(String(describing: served.error))")
        #expect(served.chunks.compactMap(\.finishReason) == ["length"])
        #expect(served.chunks.allSatisfy { ($0.contentDelta ?? "").isEmpty })
        let call = Self.streamedCall(served.chunks)
        if clientStreams {
            #expect(call.name == "write_file")
            #expect((try? JSONDecoder().decode([String: Value].self, from: Data(call.arguments.utf8))) == nil)
        } else {
            #expect(call.name == nil && call.arguments.isEmpty)
        }
        let off = try await Self.serveQwen(text, finish: "length", choice: .mode(.required), reasoning: false,
            clientStreams: clientStreams) {
            $0.cutAnswersEndAtLength = false
        }
        #expect(off.error.map { ProviderLoop.mapInferenceErrorToStatus($0) } == 422)
    }

    /// `parallel_tool_calls: false` keeps the first call (`ParallelToolCallPolicy`):
    /// a whole first call leaves, and a second the limit cut never does,
    /// withheld or streamed.
    @Test(arguments: [false, true])
    func aSecondWithheldCallCutAtTheLimitLeavesTheFirst(clientStreams: Bool) async throws {
        let first = "<tool_call>\n<function=write_file>\n<parameter=path>\nfib.py\n</parameter>\n"
            + "<parameter=content>\nprint(1)\n</parameter>\n</function>\n</tool_call>"
        let served = try await Self.serveQwen(first + "\n" + Self.pathOnlyUnclosed, finish: "length",
            choice: .mode(.required), parallel: false, reasoning: false, clientStreams: clientStreams)
        #expect(served.error == nil, "\(String(describing: served.error))")
        let call = Self.streamedCall(served.chunks)
        #expect(call.name == "write_file")
        #expect(try JSONDecoder().decode([String: Value].self, from: Data(call.arguments.utf8))
            == ["path": .string("fib.py"), "content": .string("print(1)")])
        #expect(served.chunks.compactMap(\.finishReason) == ["tool_calls"])
    }

    /// Withheld calls at a cut (a client that does not stream) are checked one
    /// by one: the whole ones leave, and only the one the limit cut is
    /// dropped, so the response ends `length`
    /// (`TokenLimitCutPolicy.cutFramesEndAtLength`; off, `tool_calls`).
    /// Streamed, the whole ones already left, each checked when its frame
    /// closed, and the one the limit cut stays open, so the response ends
    /// `length` as an `auto` stream does.
    @Test(arguments: [false, true])
    func wholeWithheldCallsLeaveBesideOneTheLimitCut(clientStreams: Bool) async throws {
        let whole = "<tool_call>\n<function=write_file>\n<parameter=path>\na.py\n</parameter>\n"
            + "<parameter=content>\nx\n</parameter>\n</function>\n</tool_call>\n"
        for framesEnd in [true, false] {
            let served = try await TokenLimitCutPolicy.$cutFramesOverride.withValue(framesEnd) {
                try await Self.serveQwen(whole + whole + Self.pathOnlyUnclosed, finish: "length",
                    choice: .mode(.required), reasoning: false, clientStreams: clientStreams)
            }
            #expect(served.error == nil, "\(String(describing: served.error))")
            #expect(served.chunks.flatMap { $0.toolCallsDelta ?? [] }.compactMap { $0.function?.name }
                == Array(repeating: "write_file", count: clientStreams ? 3 : 2))
            #expect(served.chunks.compactMap(\.finishReason)
                == [clientStreams || framesEnd ? "length" : "tool_calls"], "\(framesEnd)")
        }
    }

    /// A frame the limit cut before any of it left, after a whole `auto`
    /// call, streamed (its name not yet fixed) or withheld: the frame is
    /// dropped, never its markup as text, and the response ends `length`,
    /// not `tool_calls`. A frame whose fragments left stays open with them
    /// and ends `length` either way. Off, the frame text and `tool_calls`
    /// return.
    @Test(arguments: [true, false])
    func aFrameCutBeforeItLeftEndsAsLength(streamsCalls: Bool) async throws {
        let whole = "<tool_call>\n<function=write_file>\n<parameter=path>\na.py\n</parameter>\n"
            + "<parameter=content>\nx\n</parameter>\n</function>\n</tool_call>\n"
        let cuts = [("<tool_call>\n<funct", false),
                    ("<tool_call>\n<function=write_file>\n<parameter=path>\nfib", true)]
        for (cut, nameFixed) in cuts {
            for framesEnd in [true, false] {
                let served = try await TokenLimitCutPolicy.$cutFramesOverride.withValue(framesEnd) {
                    try await Self.serveQwen(whole + cut, finish: "length", strict: false, reasoning: false) {
                        $0.streamToolCalls = streamsCalls
                    }
                }
                let label = "streamed \(streamsCalls), \(cut), on \(framesEnd)"
                #expect(served.error == nil, "\(label): \(String(describing: served.error))")
                let exposedOpen = streamsCalls && nameFixed
                let indexes = Set(served.chunks.flatMap { $0.toolCallsDelta ?? [] }.compactMap(\.index))
                #expect(indexes.count == (exposedOpen ? 2 : 1), "\(label)")
                let content = served.chunks.compactMap(\.contentDelta).joined()
                #expect(content.contains("<tool_call>") == (!framesEnd && !exposedOpen), "\(label): \(content)")
                #expect(served.chunks.compactMap(\.finishReason)
                    == [framesEnd || exposedOpen ? "length" : "tool_calls"], "\(label)")
            }
        }
    }

    /// The cut rule (`TokenLimitCutPolicy`): a start tag the cut left partial
    /// after a whole call opens no call. The response finishes `tool_calls`
    /// with that call, the text before the tag stays, and the tag's text is
    /// dropped; off, it is shown as before.
    @Test(arguments: [false, true])
    func aPartialStartTagAtTheCutIsDropped(clientStreams: Bool) async throws {
        let whole = "<tool_call>\n<function=write_file>\n<parameter=path>\na.py\n</parameter>\n"
            + "<parameter=content>\nx\n</parameter>\n</function>\n</tool_call>\n"
        for framesEnd in [true, false] {
            let served = try await TokenLimitCutPolicy.$cutFramesOverride.withValue(framesEnd) {
                try await Self.serveQwen(whole + "Done. <tool_", finish: "length", strict: false, reasoning: false,
                    clientStreams: clientStreams)
            }
            let label = "streams \(clientStreams), on \(framesEnd)"
            #expect(served.error == nil, "\(label): \(String(describing: served.error))")
            let content = served.chunks.compactMap(\.contentDelta).joined()
            #expect(content.contains("Done."), "\(label): \(content)")
            #expect(content.contains("<tool_") == !framesEnd, "\(label): \(content)")
            let indexes = Set(served.chunks.flatMap { $0.toolCallsDelta ?? [] }.compactMap(\.index))
            #expect(indexes.count == 1, "\(label)")
            #expect(served.chunks.compactMap(\.finishReason) == ["tool_calls"], "\(label)")
        }
    }

    /// The cut rule's second case: a cut after a call's `</function>`, before
    /// `</tool_call>`, leaves a complete call, returned with finish
    /// `tool_calls`, streamed or withheld. The flush completes a call only
    /// when its payload closed (`NativeToolStreamRouter.flushCompletesWholeCalls`).
    @Test(arguments: [false, true])
    func aCutAfterTheFunctionCloseReturnsTheCall(clientStreams: Bool) async throws {
        let whole = "<tool_call>\n<function=write_file>\n<parameter=path>\na.py\n</parameter>\n"
            + "<parameter=content>\nx\n</parameter>\n</function>\n</tool_call>\n"
        let closed = "<tool_call>\n<function=write_file>\n<parameter=path>\nb.py\n</parameter>\n"
            + "<parameter=content>\ny\n</parameter>\n</function>\n"
        let served = try await Self.serveQwen(whole + closed, finish: "length", strict: false, reasoning: false,
            clientStreams: clientStreams)
        #expect(served.error == nil, "\(String(describing: served.error))")
        let calls = served.chunks.flatMap { $0.toolCallsDelta ?? [] }
        #expect(calls.compactMap { $0.function?.name } == ["write_file", "write_file"], "streams \(clientStreams)")
        #expect(Set(calls.compactMap(\.index)).count == 2, "streams \(clientStreams)")
        #expect(served.chunks.compactMap(\.finishReason) == ["tool_calls"], "streams \(clientStreams)")
        // Cut inside the second call's arguments instead: still `length`.
        let inside = "<tool_call>\n<function=write_file>\n<parameter=path>\nb.py\n</parameter>\n"
            + "<parameter=content>\ny"
        let cut = try await Self.serveQwen(whole + inside, finish: "length", strict: false, reasoning: false,
            clientStreams: clientStreams)
        #expect(cut.error == nil, "\(String(describing: cut.error))")
        #expect(cut.chunks.compactMap(\.finishReason) == ["length"], "streams \(clientStreams)")
    }

    // MARK: - A response the limit ended after whole calls (`LengthFinishWithCallsPolicy`)

    private static let wholeCall = "<tool_call>\n<function=write_file>\n<parameter=path>\na.py\n</parameter>\n"
        + "<parameter=content>\nx\n</parameter>\n</function>\n</tool_call>"

    /// Each call fragment that left, name and arguments (ids aside).
    private static func callFragments(_ chunks: [ProviderLoop.StreamChunkExtract]) -> [String] {
        chunks.flatMap { $0.toolCallsDelta ?? [] }.map { ($0.function?.name ?? "") + "|" + ($0.function?.arguments ?? "") }
    }

    /// A scripted engine row: the text one character at a time, then the
    /// finish; `setting` is the switch's explicit value (the tool grammar off).
    private static func scripted(_ text: String, finish: String, setting: Bool?) -> LenientRoutedEngine {
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for chunk in text.map(String.init) { upstream.continuation.yield(.chunk(chunk)) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 30, tokensPerSecond: 0,
            finishReason: finish))
        upstream.continuation.finish()
        var routed = LenientRoutedEngine(upstream: upstream.stream, reasoningPrefix: nil)
        routed.lengthSetting = setting
        return routed
    }

    /// The table, served (Chat stream, streamed `auto` calls all closed at the
    /// limit; `inklingAutoTools` stands for the forwarder's `appliesByDefault`):
    /// an Inkling 2 `auto` request with tools and unset → `length`; any other
    /// request and unset → `tool_calls`, today's label; an explicit `1` or `0`
    /// wins in both. The same calls leave in every row.
    @Test(arguments: [true, false])
    func theServedFinishFollowsTheRequestUnlessSet(inklingAutoTools: Bool) async throws {
        let text = Self.thought + Self.wholeCall + "\n" + Self.wholeCall + "\n"
        let rows: [(setting: Bool?, finish: String)] = [
            (nil, inklingAutoTools ? "length" : "tool_calls"), (true, "length"), (false, "tool_calls"),
        ]
        var fragments: [[String]] = []
        for row in rows {
            let served = try await Self.serveQwen(text, finish: "length", strict: false) {
                $0.inklingAutoTools = inklingAutoTools
                $0.lengthSetting = row.setting
            }
            let label = "Inkling auto tools \(inklingAutoTools), setting \(String(describing: row.setting))"
            #expect(served.error == nil, "\(label): \(String(describing: served.error))")
            #expect(served.chunks.compactMap(\.finishReason) == [row.finish], "\(label)")
            #expect(served.chunks.flatMap { $0.toolCallsDelta ?? [] }.compactMap { $0.function?.name }
                == ["write_file", "write_file"], "\(label)")
            fragments.append(Self.callFragments(served.chunks))
        }
        #expect(Set(fragments).count == 1)
    }

    /// What the cut rule returns as `tool_calls` (`TokenLimitCutPolicy`), with
    /// `cutFramesEndAtLength` on: a later frame `parallel_tool_calls: false`
    /// drops, a cut after a call's `</function>`, a partial start tag, text
    /// after the calls; streamed or withheld. On, each finishes `length`, and
    /// the same calls and text leave.
    @Test(arguments: [false, true])
    func whatTheCutRuleReturnsAsToolCallsFinishesLengthWhenOn(clientStreams: Bool) async throws {
        let closed = "<tool_call>\n<function=write_file>\n<parameter=path>\nb.py\n</parameter>\n"
            + "<parameter=content>\ny\n</parameter>\n</function>\n"
        let cases: [(text: String, strict: Bool, choice: OpenAIToolChoice?, parallel: Bool?)] = [
            (Self.wholeCall + "\n" + Self.pathOnlyUnclosed, true, .mode(.required), false),
            (Self.wholeCall + "\n" + closed, false, nil, nil),
            (Self.wholeCall + "\nDone. <tool_", false, nil, nil),
            (Self.wholeCall + "\nDone with both", false, nil, nil),
        ]
        for (index, c) in cases.enumerated() {
            let off = try await Self.serveCut(c.text, strict: c.strict, choice: c.choice, parallel: c.parallel,
                clientStreams: clientStreams, setting: false)
            let on = try await Self.serveCut(c.text, strict: c.strict, choice: c.choice, parallel: c.parallel,
                clientStreams: clientStreams, setting: true)
            #expect(off.error == nil && on.error == nil, "\(index): \(String(describing: off.error ?? on.error))")
            #expect(off.chunks.compactMap(\.finishReason) == ["tool_calls"], "\(index)")
            #expect(on.chunks.compactMap(\.finishReason) == ["length"], "\(index)")
            #expect(!Self.callFragments(on.chunks).isEmpty, "\(index)")
            #expect(Self.callFragments(on.chunks) == Self.callFragments(off.chunks), "\(index)")
            #expect(on.chunks.compactMap(\.contentDelta).joined() == off.chunks.compactMap(\.contentDelta).joined(),
                "\(index)")
        }
    }

    /// One answer the limit cut, with `cutFramesEndAtLength` on.
    private static func serveCut(
        _ text: String, strict: Bool, choice: OpenAIToolChoice?, parallel: Bool?, clientStreams: Bool, setting: Bool?
    ) async throws -> (chunks: [ProviderLoop.StreamChunkExtract], error: Error?) {
        try await TokenLimitCutPolicy.$cutFramesOverride.withValue(true) {
            try await Self.serveQwen(text, finish: "length", strict: strict, choice: choice, parallel: parallel,
                reasoning: false, clientStreams: clientStreams) { $0.lengthSetting = setting }
        }
    }

    /// The collected surfaces: Chat finishes `length`, and a Responses response
    /// ends `incomplete` (`max_output_tokens`), when on; the calls are the
    /// same either way.
    @Test func collectedChatAndResponsesKeepTheLimitWhenOn() async throws {
        let text = Self.wholeCall + "\n" + Self.wholeCall + "\n"
        let tools = try JSONDecoder().decode([OpenAITool].self, from: Data(Self.tools(strict: false).utf8))
        let model = "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp"
        func service(_ on: Bool) -> MLXOpenAIService {
            MLXOpenAIService(engine: Self.scripted(text, finish: "length", setting: on), idProvider: { "\($0)_fixed" })
        }
        let chat = OpenAIChatCompletionRequest(
            model: model, messages: [.init(role: .user, content: .text("Write it."))], tools: tools)
        let off = try await service(false).createChatCompletion(request: chat)
        let on = try await service(true).createChatCompletion(request: chat)
        #expect(off.choices.first?.finishReason == "tool_calls")
        #expect(on.choices.first?.finishReason == "length")
        #expect(on.choices.first?.message.toolCalls?.map(\.function.name) == ["write_file", "write_file"])
        #expect(on.choices.first?.message.toolCalls == off.choices.first?.message.toolCalls)
        let responses = OpenAIResponseRequest(model: model, input: .text("Write it."), tools: tools, store: false)
        let offResponse = try await service(false).createResponse(request: responses)
        let onResponse = try await service(true).createResponse(request: responses)
        #expect(offResponse.status == .completed && offResponse.incompleteDetails == nil)
        #expect(onResponse.status == .incomplete && onResponse.incompleteDetails?.reason == "max_output_tokens")
        let onCalls = onResponse.output.filter { $0.type == "function_call" }
        #expect(onCalls.count == 2)
        #expect(onCalls == offResponse.output.filter { $0.type == "function_call" })
    }

    /// The confirm stage's check: on changes one thing, the finish word of a
    /// response the limit ended after whole calls; its calls, text and usage
    /// are the same bytes. A response the limit did not end after calls (calls
    /// that stopped, a text answer the limit cut, one that stopped) is
    /// unchanged. Ids are fixed and the `created` second set to 0.
    @Test(arguments: [false, true])
    func onChangesOnlyTheFinishWordOfALimitEndedResponse(clientStreams: Bool) async throws {
        // `offToolCalls`: today's finish word with the switch off, `tool_calls` whenever calls left (the
        // SDK keeps it unless the engine's info says the limit cut a call); a response whose calls
        // stopped normally (row 2) finishes `tool_calls` either way.
        let cases: [(text: String, finish: String, changes: Bool, offToolCalls: Bool)] = [
            (Self.wholeCall + "\n" + Self.wholeCall + "\nDone", "length", true, true),
            (Self.wholeCall + "\n" + Self.wholeCall, "stop", false, true),
            ("The answer is", "length", false, false),
            ("The answer is 42.", "stop", false, false),
        ]
        let tools = try JSONDecoder().decode([OpenAITool].self, from: Data(Self.tools(strict: false).utf8))
        let finishWord = #""finish_reason":"tool_calls""#
        for c in cases {
            let request = OpenAIChatCompletionRequest(
                model: "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp", messages: [.init(role: .user, content: .text("Write it."))],
                tools: tools, stream: clientStreams, streamOptions: .init(includeUsage: true))
            func service(_ on: Bool) -> MLXOpenAIService {
                MLXOpenAIService(engine: Self.scripted(c.text, finish: c.finish, setting: on),
                    idProvider: { "\($0)_fixed" })
            }
            func frames(_ on: Bool) async throws -> [String] {
                var frames: [String] = []
                for try await frame in try await service(on).streamChatCompletionFrames(request: request) {
                    frames.append(frame.replacingOccurrences(
                        of: #""created":[0-9]+"#, with: #""created":0"#, options: .regularExpression))
                }
                return frames
            }
            let offFrames = try await frames(false)
            let onFrames = try await frames(true)
            #expect(!offFrames.isEmpty)
            #expect(offFrames.joined().contains(finishWord) == c.offToolCalls, "\(c.finish)")
            let expected = c.changes
                ? offFrames.map { $0.replacingOccurrences(of: finishWord, with: #""finish_reason":"length""#) }
                : offFrames
            #expect(onFrames == expected, "\(c.finish)")
            var collected = request
            collected.stream = false
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var offBody = try await service(false).createChatCompletion(request: collected)
            var onBody = try await service(true).createChatCompletion(request: collected)
            offBody.created = 0
            onBody.created = 0
            if c.changes {
                #expect(offBody.choices.first?.finishReason == "tool_calls")
                offBody.choices[0].finishReason = "length"
            }
            #expect(try encoder.encode(onBody) == encoder.encode(offBody), "\(c.finish)")
        }
    }

    /// Nothing left during generation: a withheld strict call that fails its
    /// check is refused before the text the end of generation flushes leaves,
    /// so the router can still fail over.
    @Test func aWithheldStrictCallIsRefusedBeforeTheFlushedTextLeaves() async throws {
        let served = try await Self.serveQwen(Self.pathOnlyCall + "<to", finish: "stop", reasoning: false) {
            $0.streamToolCalls = false
        }
        #expect(classifyToolNoncomplianceCheck(try #require(served.error)) == .schema)
        #expect(served.chunks.allSatisfy { ($0.contentDelta ?? "").isEmpty && $0.toolCallsDelta == nil })
    }

    // MARK: - Withheld answers at the forwarder

    private struct Forwarded {
        var content = "", reasoning = "", calls = 0
        var stopReason: String?
        var error: (any Error)?
    }

    /// The production forwarder over scripted chunks and an engine finish.
    private static func forward(
        _ prepared: ToolChoicePromptPolicy.Prepared, _ output: [String], finish: String,
        handler: BatchedToolStreamHandler? = nil, nativePrefix: String? = nil
    ) async throws -> Forwarded {
        let upstream = AsyncStream<GenerationEvent> { continuation in
            for chunk in output { continuation.yield(.chunk(chunk)) }
            continuation.yield(.info(promptTokens: 1, completionTokens: output.count, tokensPerSecond: 0,
                finishReason: finish))
            continuation.finish()
        }
        let stream = try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: "fixture"),
            toolHandler: handler, nativeReasoningPrefix: nativePrefix)
        var forwarded = Forwarded()
        do {
            for try await event in stream {
                switch event {
                case .parsed(let parsed):
                    forwarded.content += parsed.content
                    forwarded.reasoning += parsed.reasoningContent ?? ""
                case .content(let text): forwarded.content += text
                case .toolCall: forwarded.calls += 1
                case .toolCallDelta(let delta): if delta.completed != nil { forwarded.calls += 1 }
                case .info(let info): forwarded.stopReason = info.stopReason
                case .logprobs: break
                }
            }
        } catch { forwarded.error = error }
        return forwarded
    }

    /// GLM's withheld JSON answer leaves as generated when the budget cut it.
    @Test func aGLMAnswerCutAtTheLimitLeavesAsGenerated() async throws {
        let request = OpenAIChatCompletionRequest(model: "m", messages: [], responseFormat: .jsonObject())
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
        #expect(prepared.glmResponseFormat != nil)
        prepared.cutAnswersEndAtLength = true
        let cut = try await Self.forward(prepared, [#"{"items":["#, #"1,"#], finish: "length")
        #expect(cut.error == nil, "\(String(describing: cut.error))")
        #expect(cut.content == #"{"items":[1,"# && cut.stopReason == "length")
        prepared.cutAnswersEndAtLength = false
        let off = try await Self.forward(prepared, [#"{"items":["#, #"1,"#], finish: "length")
        #expect(off.error is MLXOpenAIServiceError && off.content.isEmpty)
        // A natural stop keeps its check (out of this switch's scope).
        prepared.cutAnswersEndAtLength = true
        #expect(try await Self.forward(prepared, ["not json"], finish: "stop").error is MLXOpenAIServiceError)
    }

    /// A cut GLM answer that already holds a whole value leaves normalized, as
    /// the candidate extraction always gave it; otherwise as generated.
    @Test func aCutGLMAnswerWithAWholeValueLeavesNormalized() async throws {
        let request = OpenAIChatCompletionRequest(model: "m", messages: [], responseFormat: .jsonObject())
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
        prepared.cutAnswersEndAtLength = true
        let fenced = try await Self.forward(prepared, ["```json\n{\"city\": \"Paris\"}\n```\n", "This object lists"],
            finish: "length")
        #expect(fenced.error == nil && fenced.stopReason == "length", "\(String(describing: fenced.error))")
        #expect(fenced.content == #"{"city": "Paris"}"#)
    }

    /// A Flint call frame the budget cut is the limit's, not a native frame
    /// failure; its raw frame is never published as text.
    @Test func aNativeFlintFrameCutAtTheLimitEndsAsLength() async throws {
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(
            (#"{"model":"RecursiveSI/flint","messages":[{"role":"user","content":"hi"}],"max_tokens":64,"#
                + #""tools":[{"type":"function","function":{"name":"weather","parameters":{"type":"object","#
                + #""properties":{"city":{"type":"string"}}}}}]}"#).utf8))
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "flint")
        let output = ["Checking.", "<tool_call>weather<arg_key>city</arg_key><arg_value>Par"]
        func run(_ endsAtLength: Bool) async throws -> Forwarded {
            var policy = prepared
            policy.cutAnswersEndAtLength = endsAtLength
            let handler = try ToolStreamPreparation.makeHandler(request: request, prepared: policy,
                modelType: "flint")
            return try await Self.forward(policy, output, finish: "length", handler: handler, nativePrefix: "")
        }
        let cut = try await run(true)
        #expect(cut.error == nil, "\(String(describing: cut.error))")
        #expect(cut.content == "Checking." && cut.calls == 0 && cut.stopReason == "length")
        #expect(try await run(false).error != nil)
    }

    // MARK: - Super

    private static let superWeather = #""tools":[{"type":"function","function":{"name":"get_weather","#
        + #""parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}]"#

    private static func superOutput(_ fields: String, streaming: Bool = true) throws -> NemotronSuperLocalOutput {
        try .init(plan: .init(body: Data(("{\"model\":\"" + NemotronSuperLocalBinding.modelID
            + "\",\"messages\":[{\"role\":\"user\",\"content\":\"q\"}]," + fields + "}").utf8)),
            streaming: streaming)
    }

    @Test func aSuperAnswerCutAtTheLimitEndsAsGenerated() throws {
        let noThinking = #","enable_thinking":false"#
        let json = #""response_format":{"type":"json_object"}"# + noThinking
        /// The output after `chunk`, finished with or without the cut; nil when refused.
        func finish(_ fields: String, _ chunk: String, cutAtLimit: Bool)
            -> (events: [MLXServerGenerationEvent], result: NemotronSuperLocalOutput.Result)?
        {
            guard var output = try? Self.superOutput(fields), (try? output.append(chunk)) != nil else { return nil }
            return try? output.finish(cutAtLimit: cutAtLimit)
        }
        let frame = "a<tool_call>\n<function=get_weather>"
        let required = Self.superWeather + #","tool_choice":"required""# + noThinking
        // An unterminated call frame: the text before it already streamed;
        // the frame is never published.
        #expect(finish(Self.superWeather + noThinking, frame, cutAtLimit: true)?.result
            == NemotronSuperLocalOutput.Result(content: "a", reasoning: nil, calls: []))
        // A forced call the budget cut.
        #expect(finish(required, "<tool_call>\n<function=get_weather>", cutAtLimit: true)?.result.calls == [])
        // A withheld structured answer the budget cut leaves as generated.
        let partial = finish(json, #"{"a":"#, cutAtLimit: true)
        #expect(partial?.result.content == #"{"a":"#)
        #expect(partial?.events.contains {
            if case .parsed(let parsed) = $0 { parsed.content == #"{"a":"# } else { false }
        } == true)
        // Without the cut (or with the switch off) each stays refused.
        #expect(finish(Self.superWeather + noThinking, frame, cutAtLimit: false) == nil)
        #expect(finish(required, "<tool_call>\n<function=get_weather>", cutAtLimit: false) == nil)
        #expect(finish(json, #"{"a":"#, cutAtLimit: false) == nil)
    }

    /// `force_nonempty_content` makes an unterminated thought the answer at a
    /// natural end; a thought the limit cut is not an answer, so nothing is
    /// promoted (no copy of the streamed reasoning, no forced-text refusal).
    @Test func aSuperThoughtCutAtTheLimitIsNotPromoted() throws {
        let force = #""chat_template_kwargs":{"force_nonempty_content":true}"#
        var json = try Self.superOutput(force + #","response_format":{"type":"json_object"}"#)
        _ = try json.append("still thinking")
        let cut = try json.finish(cutAtLimit: true)
        #expect(cut.result.content.isEmpty && cut.result.reasoning == "still thinking")
        var forced = try Self.superOutput(force + "," + Self.superWeather + #","tool_choice":"required""#)
        _ = try forced.append("still thinking")
        var failure: (any Error)?
        do { #expect(try forced.finish(cutAtLimit: true).result.calls.isEmpty) } catch { failure = error }
        #expect(failure == nil, "\(String(describing: failure))")
    }

    /// The relay's terminal decides: a cut answer ends `length` as generated;
    /// at a natural stop the held answer still fails, and none of it leaks.
    @Test(arguments: ["length", "stop"])
    func theSuperRelayEndsACutAnswerAsLength(finish: String) async throws {
        let pair = AsyncThrowingStream<MLXServerGenerationEvent, Error>.makeStream()
        let relay = SuperImageHTTPRelay(continuation: pair.continuation,
            output: try Self.superOutput(#""response_format":{"type":"json_object"},"enable_thinking":false"#))
        await relay.accept(.chunk(#"{"a":"#))
        await relay.accept(.info(promptTokens: 1, completionTokens: 2, tokensPerSecond: 0, finishReason: finish))
        await relay.complete()
        var content = ""
        var stopReason: String?
        var failure: (any Error)?
        do {
            for try await event in pair.stream {
                switch event {
                case .parsed(let parsed): content += parsed.content
                case .info(let info): stopReason = info.stopReason
                default: break
                }
            }
        } catch { failure = error }
        if finish == "length" {
            #expect(failure == nil && content == #"{"a":"# && stopReason == "length")
        } else {
            #expect(failure != nil && content.isEmpty && stopReason == nil)
        }
    }
}

/// The production prompt policy, parser resolution and forwarder over a
/// scripted engine row, with each switch as the serving path sets it.
private struct LenientRoutedEngine: MLXServerEngine {
    let upstream: AsyncStream<GenerationEvent>
    var reasoningPrefix: String?
    var modelType = "qwen3_5"
    var strictCallsAsGenerated = true
    var cutAnswersEndAtLength = true
    /// An Inkling 2 `auto` request with tools (the forwarder's
    /// `LengthFinishWithCallsPolicy.appliesByDefault`), and the length switch's
    /// explicit value: off unless a test sets either.
    var inklingAutoTools = false
    var lengthSetting: Bool? = nil
    var streamToolCalls = true

    func availableModels() async throws -> [MLXServerModel] { [] }

    func streamChatCompletion(
        request: OpenAIChatCompletionRequest
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.strictCallsAsGenerated = strictCallsAsGenerated
        prepared.cutAnswersEndAtLength = cutAnswersEndAtLength
        prepared = prepared.keepingLength(inklingAutoTools: inklingAutoTools, setting: lengthSetting)
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: modelType, streamToolCalls: streamToolCalls)
        return try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model),
            reasoningPrefix: reasoningPrefix, toolHandler: handler)
    }

    func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
    func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
    func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }
}
