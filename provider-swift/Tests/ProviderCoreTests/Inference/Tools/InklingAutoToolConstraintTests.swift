import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// Inkling 2's `auto` tool grammar (`InklingAutoToolConstraint`): every call
/// held to a declared name and its schema, thoughts and answers free, and the
/// choice to call still the model's. The byte tokenizer and tools are the
/// forced-call suite's.
@Suite("Inkling 2 auto tool grammar")
struct InklingAutoToolConstraintTests {
    typealias T = InklingByteTestTokenizer
    typealias F = InklingForcedToolCallTests

    static let end = "<|content_model_end_sampling|>"
    static let calculateCall = F.call("calculate", #"{"name":"calculate","args":{"expression":"2+2"}}"#)
    static let weatherCall = F.call("get_current_weather",
        #"{"name":"get_current_weather","args":{"location":"Boston"}}"#)

    static func answer(_ text: String) -> String { "<|message_model|><|content_text|>" + text + "<|end_message|>" }

    static func byte(_ character: Character) -> Int { Int(character.asciiValue!) }

    static func constraint(
        tools: [[String: Any]] = [F.weather, F.calculate], parallel: Bool? = nil, maxTokens: Int = 4_096,
        start: InklingAutoToolConstraint.Start = .boundary,
        maximumStates: Int = InklingAutoToolConstraint.defaultMaximumStates
    ) throws -> InklingAutoToolConstraint {
        let prepared = try F.prepared("auto", tools: tools, parallel: parallel)
        return try InklingAutoToolConstraint(tools: #require(prepared.compiledTools),
            allowsParallel: prepared.allowsParallelCalls, tokenizer: T(), vocabulary: F.vocabulary(),
            requestStopTokenIDs: T.stops, maxTokens: maxTokens, start: start, maximumStates: maximumStates)
    }

    static func request(json: Bool = false) throws -> OpenAIChatCompletionRequest {
        var body: [String: Any] = [
            "model": "thinkingmachines/Inkling-2-Mini",
            "messages": [["role": "user", "content": "Hi, how are you?"]],
            "tools": [F.weather, F.calculate],
            "tool_choice": "auto",
        ]
        if json { body["response_format"] = ["type": "json_object"] }
        return try ProviderLoop.decodeOpenAIRequest(try JSONSerialization.data(withJSONObject: body),
            modelType: "inkling2_loop")
    }

    /// Feeds `tokens` as the sampler would: each must be allowed at its budget
    /// before it is confirmed. The final state (-1 after a stop), or nil at the
    /// first token refused.
    static func walk(_ tokens: [Int], _ constraint: InklingAutoToolConstraint, from initial: Int = 0) -> Int? {
        var state = initial
        for (offset, token) in tokens.enumerated() {
            let remaining = constraint.maxTokens - offset
            guard state >= 0, constraint.allowedTokenIDs(state: state, remainingTokens: remaining).contains(token),
                  let next = constraint.nextState(state: state, tokenID: token) else { return nil }
            state = next
        }
        return state
    }

    static func walk(_ text: String, _ constraint: InklingAutoToolConstraint, from initial: Int = 0) -> Int? {
        walk(T.tokens(text), constraint, from: initial)
    }

    // MARK: - The choice

    @Test func theModelStillChoosesWhetherToCall() throws {
        let constraint = try Self.constraint()
        for output in [
            Self.answer("I am fine, thanks.") + Self.end,
            F.thought("A greeting; no tool is needed.") + Self.answer("Hello!") + Self.end,
            F.thought("They want the weather.") + Self.weatherCall + Self.end,
            Self.answer("Let me check.") + Self.weatherCall + Self.end,
            Self.calculateCall + Self.end,
            Self.end,
        ] {
            #expect(Self.walk(output, constraint) == -1, "\(output)")
        }
        // One thought, before any call or answer.
        #expect(Self.walk(Self.answer("Hi.") + F.thought("Hmm."), constraint) == nil)
        #expect(Self.walk(F.thought("Hmm.") + F.thought("Hmm."), constraint) == nil)
    }

    @Test func aPromptOpenAtTheModelMessageStartsAtItsHeader() throws {
        let constraint = try Self.constraint(start: .header)
        #expect(Self.walk("<|content_thinking|>ok<|end_message|>" + Self.calculateCall + Self.end, constraint) == -1)
        #expect(Self.walk("<|content_text|>Hi.<|end_message|>" + Self.end, constraint) == -1)
    }

    // MARK: - Calls

    @Test func onlyADeclaredNameOpensACall() throws {
        let constraint = try Self.constraint()
        let header = try #require(Self.walk("<|message_model|>", constraint))
        let allowed = constraint.allowedTokenIDs(state: header, remainingTokens: 4_000)
        #expect(allowed.contains(T.contentText) && allowed.contains(T.contentThinking))
        for refused in [T.toolError, T.invokeText, T.invokeJSON, T.endOfSampling, T.endMessage] {
            #expect(!allowed.contains(refused), "\(refused)")
        }
        #expect(Set(allowed.filter { $0 < 256 }) == [Self.byte("c"), Self.byte("g")])
        // No undeclared function and no nameless call (UnknownName, MissingName).
        #expect(Self.walk(F.call("get_weather", #"{"name":"get_weather","args":{"location":"Boston"}}"#),
                          constraint) == nil)
        #expect(Self.walk("<|message_model|><|content_invoke_tool_json|>", constraint) == nil)
        #expect(Self.walk("<|message_model|><|content_invoke_tool_text|>", constraint) == nil)
    }

    @Test func theBodyFollowsTheFunctionsSchema() throws {
        let constraint = try Self.constraint()
        for body in [
            #"{"name":"calculate","args":{"expression":2}}"#,
            #"{"name":"calculate","args":{"expression":"1","extra":true}}"#,
            #"{"name":"get_current_weather","args":{"expression":"1"}}"#,
            #"{"name":"calculate"}"#,
            #"{"name":"calculate","args":{}}"#,
            #"{"name":"calculate","arguments":{"expression":"1"}}"#,
            "calculate(2+2)",
        ] {
            #expect(Self.walk(F.call("calculate", body) + Self.end, constraint) == nil, "\(body)")
        }
        // `<|end_message|>` closes the body only once its object is complete.
        let open = try #require(Self.walk(
            #"<|message_model|>calculate<|content_invoke_tool_json|>{"name":"calculate","args":{"expression":"1"}"#,
            constraint))
        #expect(!constraint.allowedTokenIDs(state: open, remainingTokens: 4_000).contains(T.endMessage))
        #expect(!constraint.allowedTokenIDs(state: open, remainingTokens: 4_000).contains(T.endOfSampling))
        #expect(Self.walk("}<|end_message|>" + Self.end, constraint, from: open) == -1)
        // The body never spells a message token as text.
        let inString = try #require(Self.walk(
            #"<|message_model|>calculate<|content_invoke_tool_json|>{"name":"calculate","args":{"expression":""#,
            constraint))
        #expect(Self.walk(Array("<|end_message|>".utf8).map(Int.init), constraint, from: inString) == nil)
    }

    @Test(arguments: [nil, true, false] as [Bool?])
    func parallelCallsFollowTheRequest(parallel: Bool?) throws {
        let constraint = try Self.constraint(parallel: parallel)
        let afterFirst = try #require(Self.walk(Self.calculateCall, constraint))
        let allowed = constraint.allowedTokenIDs(state: afterFirst, remainingTokens: 4_000)
        #expect(allowed.contains(T.endOfSampling))
        #expect(allowed.contains(T.messageModel) == (parallel != false))
        #expect((Self.walk(Self.calculateCall + Self.weatherCall + Self.end, constraint) == -1) == (parallel != false))
        // An answer follows calls only where another call could.
        #expect((Self.walk(Self.calculateCall + Self.answer("Done.") + Self.end, constraint) == -1)
            == (parallel != false))
    }

    @Test func noCallOpensBelowItsReserve() throws {
        let constraint = try Self.constraint(maxTokens: 400)
        let header = try #require(Self.walk("<|message_model|>", constraint))
        let below = constraint.allowedTokenIDs(state: header, remainingTokens: constraint.callReserve - 1)
        #expect(!below.contains(Self.byte("c")) && !below.contains(Self.byte("g")))
        // An answer or a thought may still open: no thought reserve under `auto`.
        #expect(below.contains(T.contentText) && below.contains(T.contentThinking))
        let at = constraint.allowedTokenIDs(state: header, remainingTokens: constraint.callReserve)
        #expect(at.contains(Self.byte("c")) && at.contains(Self.byte("g")))
    }

    // MARK: - Free spans

    @Test func thoughtsAndAnswersAreFreeSpans() throws {
        let constraint = try Self.constraint()
        let thinking = try #require(Self.walk("<|message_model|><|content_thinking|>", constraint))
        #expect(constraint.isFreeSpan(state: thinking))
        let mask = constraint.allowedTokenIDs(state: thinking, remainingTokens: 4_000)
        // Every piece, `<|end_message|>` and the stops, whatever the budget.
        #expect(mask.filter { $0 < 256 }.count == 256)
        #expect(mask.contains(T.endMessage) && mask.contains(T.endOfSampling))
        #expect(!mask.contains(T.messageModel) && !mask.contains(T.invokeJSON))
        #expect(constraint.allowedTokenIDs(state: thinking, remainingTokens: 1) == mask)
        #expect(constraint.maskCacheKey(state: thinking, remainingTokens: 1) == thinking)
        #expect(constraint.isFreeSpanContinuation(state: thinking, tokenID: Self.byte("a")))
        for token in [Self.byte("<"), T.endMessage, T.endOfSampling, T.messageModel] {
            #expect(!constraint.isFreeSpanContinuation(state: thinking, tokenID: token), "\(token)")
        }
        // A thought never spells a message token as text.
        #expect(Self.walk(Array("<|end_message|>".utf8).map(Int.init), constraint, from: thinking) == nil)
        // An answer is a free span once it can no longer be a call header.
        let answerStart = try #require(Self.walk("<|message_model|><|content_text|>", constraint))
        #expect(!constraint.isFreeSpan(state: answerStart))
        let answering = try #require(Self.walk("<|message_model|><|content_text|>Sure", constraint))
        #expect(constraint.isFreeSpan(state: answering))
        #expect(constraint.isFreeSpanContinuation(state: answering, tokenID: Self.byte(" ")))
        // A preview interns nothing.
        let count = constraint.cachedStateCount
        #expect(constraint.isFreeSpanContinuation(state: thinking, tokenID: Self.byte("z")))
        #expect(constraint.cachedStateCount == count)
        // Message boundaries, headers and call bodies are not free spans.
        let header = try #require(Self.walk("<|message_model|>", constraint))
        let body = try #require(Self.walk("<|message_model|>calculate<|content_invoke_tool_json|>{", constraint))
        for state in [0, header, body] { #expect(!constraint.isFreeSpan(state: state)) }
    }

    /// A prompt that ends inside an open answer (`Inkling2AnswerPrefill`):
    /// the answer may open with a declared function's call, as the lexer reads
    /// it, and with no other name.
    @Test func anAnswerMayOpenWithADeclaredCallOnly() throws {
        let constraint = try Self.constraint(start: .answer)
        let body = #"{"name":"calculate","args":{"expression":"1"}}"#
        #expect(Self.walk("calculate<|content_invoke_tool_json|>" + body + "<|end_message|>" + Self.end,
                          constraint) == -1)
        #expect(Self.walk("It is 2.<|end_message|>" + Self.end, constraint) == -1)
        for refused in ["calc<|content_invoke_tool_json|>", "calculatex<|content_invoke_tool_json|>",
                        "get_weather<|content_invoke_tool_json|>", "Sure: calculate<|content_invoke_tool_json|>"] {
            #expect(Self.walk(refused, constraint) == nil, "\(refused)")
        }
        // The call's opener is its token, never its spelling.
        #expect(Self.walk(T.tokens("calculate") + Array("<|content_invoke_tool_json|>".utf8).map(Int.init),
                          constraint) == nil)
    }

    /// The grammar's output is what the channel lexer reads as a call.
    @Test(arguments: [false, true])
    func theFramedCallIsWhatTheLexerReads(startsInAnswer: Bool) throws {
        let prepared = try F.prepared("auto")
        var router = NativeToolStreamRouter(handler: nil, requiresToolCall: prepared.requiresToolCall,
            nativePrefix: nil, tools: prepared.tools?.map { $0.toolSpec() }, streamedCalls: prepared,
            nativeInklingChannels: true, inklingStreamsCalls: false, inklingStartsInAnswer: startsInAnswer)
        let body = #"{"name":"calculate","args":{"expression":"0"}}"#
        let output = startsInAnswer
            ? "calculate<|content_invoke_tool_json|>" + body + "<|end_message|>" + Self.end
            : F.thought("A calculation.") + F.call("calculate", body) + Self.end
        #expect(Self.walk(output, try Self.constraint(start: startsInAnswer ? .answer : .boundary)) == -1)
        _ = try router.process(output)
        _ = try router.finishText()
        let calls = try router.finishCompleteCalls(truncated: false).calls
        #expect(calls.map(\.function.name) == ["calculate"])
        #expect(calls.first?.function.arguments == ["expression": .string("0")])
    }

    @Test func exhaustedStatesReleaseTheRest() throws {
        let constraint = try Self.constraint(maximumStates: 2)
        let header = try #require(Self.walk("<|message_model|>", constraint))
        let released = try #require(constraint.nextState(state: header, tokenID: T.contentText))
        #expect(released == InklingAutoToolConstraint.releasedState)
        let mask = constraint.allowedTokenIDs(state: released, remainingTokens: 10)
        #expect(mask.contains(Self.byte("a")) && mask.contains(T.messageModel) && mask.contains(T.endOfSampling))
        #expect(constraint.nextState(state: released, tokenID: T.invokeJSON) == released)
        #expect(constraint.nextState(state: released, tokenID: T.endOfSampling) == -1)
        #expect(!constraint.isFreeSpan(state: released))
    }

    // MARK: - Admission

    @Test func onlyAutoWithDeclaredToolsIsACandidate() throws {
        let type = "inkling2_loop"
        #expect(InklingAutoToolGrammar.isCandidate(prepared: try F.prepared("auto"), modelType: type, enabled: true))
        #expect(!InklingAutoToolGrammar.isCandidate(prepared: try F.prepared("auto"), modelType: type, enabled: false))
        #expect(!InklingAutoToolGrammar.isCandidate(prepared: try F.prepared("auto"), modelType: "gpt_oss",
                                                    enabled: true))
        for choice in ["required", "none"] {
            #expect(!InklingAutoToolGrammar.isCandidate(prepared: try F.prepared(choice), modelType: type,
                                                        enabled: true), "\(choice)")
        }
    }

    /// The prompt's tail picks the start; a request it cannot serve is
    /// declined (nil: served as before), never refused.
    @Test func theBuilderReadsThePromptBoundaryAndDeclines() throws {
        let handle = TokenizerHandle(T())
        let prepared = try F.prepared("auto")
        let plain = try Self.request()
        func build(_ tail: String, request: OpenAIChatCompletionRequest, logprobs: Bool = false,
                   runs: Bool = true, budget: Bool = false) -> InklingAutoToolConstraint? {
            InklingAutoToolGrammar.constraint(prepared: prepared, request: request, tokenizer: handle,
                maxTokens: 4_096, stopTokenIDs: T.stops,
                promptTokens: T.tokens("<|message_user|><|content_text|>hi" + tail),
                logprobs: logprobs, runsTokenConstraints: runs, thoughtBudget: budget)
        }
        let boundary = try #require(build("<|end_message|>", request: plain))
        #expect(boundary.allowedTokenIDs(state: 0, remainingTokens: 4_000) == [T.endOfSampling, T.messageModel].sorted())
        let header = try #require(build("<|end_message|><|message_model|>", request: plain))
        #expect(header.allowedTokenIDs(state: 0, remainingTokens: 4_000).contains(T.contentText))
        let answer = try #require(build("<|end_message|><|message_model|><|content_text|>", request: plain))
        #expect(answer.allowedTokenIDs(state: 0, remainingTokens: 4_000).contains(Self.byte("I")))
        #expect(build("", request: plain) == nil)
        #expect(build("<|end_message|>", request: plain, logprobs: true) == nil)
        #expect(build("<|end_message|>", request: plain, runs: false) == nil)
        #expect(build("<|end_message|>", request: plain, budget: true) == nil)
        #expect(build("<|end_message|>", request: try Self.request(json: true)) == nil)
    }

    /// The constrained row keeps the loop guard, without the thought exit,
    /// whose continuation would be submitted without the grammar.
    @Test func theLoopGuardStaysWithoutTheThoughtExit() throws {
        let (request, prepared) = try Inkling2LoopGuardTests.prepared(tools: true)
        let exit = GenerationLoopExitThinking(
            openMarker: "<|content_thinking|>", closeMarker: "<|end_message|>",
            exitTokens: [T.endMessage, T.messageModel, T.contentText],
            exitText: "<|end_message|><|message_model|><|content_text|>", startsInside: false,
            record: GenerationLoopExitRecord())
        let setting = GenerationLoopGuardPolicy.Setting.modelTypes(GenerationLoopGuardPolicy.defaultModelTypes)
        let unconstrained = try #require(GenerationLoopGuardPolicy.resolve(
            modelType: "inkling2_loop", request: request, prepared: prepared, tokenConstraint: nil,
            setting: setting, exitThinking: exit))
        #expect(unconstrained.exitThinking != nil)
        let guarded = try #require(GenerationLoopGuardPolicy.resolve(
            modelType: "inkling2_loop", request: request, prepared: prepared,
            tokenConstraint: try Self.constraint(), setting: setting, exitThinking: exit))
        #expect(guarded.exitThinking == nil)
    }

    /// Constraint spans turn on for the served Inkling 2 builds only while the
    /// grammar is on; the operator's `0` still wins.
    @Test func freeSpansDraftOnInklingOnlyWithTheGrammar() throws {
        let id = try #require(Inkling2ModelIdentity.servedModelIDs.first)
        func spans(_ modelId: String, grammar: Bool, environment: [String: String] = [:]) -> Bool {
            var config = CBv2MTPConfig(enabled: true, freeSpanSpeculation: false)
            SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: modelId, environment: environment,
                processEnvironment: [:], inklingGrammarSpans: grammar)
            return config.freeSpanSpeculation
        }
        #expect(SDKFeatureDefaults.inklingGrammarSpansBuilds == Inkling2ModelIdentity.servedModelIDs)
        #expect(spans(id, grammar: true))
        #expect(!spans(id, grammar: false))
        #expect(!spans(id, grammar: true, environment: [SDKFeatureDefaults.constraintSpansKey: "0"]))
        #expect(!spans("gemma-4-26b-qat-4bit", grammar: true))
        #expect(spans("EigenLabs/Qwen3.8-27B-4bit-mtp", grammar: false))
    }

    @Test("`DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR` is on unless set off; its rollback reaches the launchd daemon")
    func theSwitch() {
        for value in [nil, "", "1", "on", "true", "yes", " ON ", "maybe"] as [String?] {
            #expect(InklingAutoToolGrammar.isEnabled(value), "\(String(describing: value))")
        }
        for value in ["0", "off", "false", "no", " OFF ", "No"] {
            #expect(!InklingAutoToolGrammar.isEnabled(value), "\(value)")
        }
        let key = InklingAutoToolGrammar.environmentKey
        #expect(key == "DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
    }

    // MARK: - Functions outside the subset keep their names (`InklingAutoToolFreeArguments`)

    /// A function whose schema uses `format`, outside the compiled subset.
    static var lookup: [String: Any] { ["type": "function", "function": [
        "name": "lookup",
        "description": "Look up an address",
        "parameters": [
            "type": "object",
            "properties": ["email": ["type": "string", "format": "email"]],
            "required": ["email"],
        ] as [String: Any],
    ] as [String: Any]] }

    /// The suite's two functions with their schemas, and `lookup` with any JSON object.
    static func namesOnlyConstraint() throws -> InklingAutoToolConstraint {
        let prepared = try F.prepared("auto")
        return try InklingAutoToolConstraint(
            tools: #require(prepared.compiledTools) + InklingAutoToolFreeArguments.namesOnly(["lookup"]),
            allowsParallel: prepared.allowsParallelCalls, tokenizer: T(), vocabulary: F.vocabulary(),
            requestStopTokenIDs: T.stops, maxTokens: 4_096)
    }

    @Test func aFunctionOutsideTheSubsetKeepsItsNameWithAnyArgumentsObject() throws {
        let constraint = try Self.namesOnlyConstraint()
        // Any JSON object, whatever its schema would say: every such call parses.
        for args in [#"{"email":"not an address"}"#, #"{"email":1,"x":[true,null,{"y":2.5}]}"#, "{}"] {
            #expect(Self.walk(F.call("lookup", #"{"name":"lookup","args":"# + args + "}") + Self.end, constraint) == -1,
                    "\(args)")
        }
        // Only an object, closed before the message ends; the body's name is the
        // header's and its key `args`; no undeclared function.
        for body in [#"{"name":"lookup","args":"x"}"#, #"{"name":"lookup","args":{"email":"x"}"#,
                     #"{"name":"calculate","args":{}}"#, #"{"name":"lookup","arguments":{}}"#] {
            #expect(Self.walk(F.call("lookup", body) + Self.end, constraint) == nil, "\(body)")
        }
        #expect(Self.walk(F.call("find", #"{"name":"find","args":{}}"#), constraint) == nil)
        // The other functions keep their schema.
        #expect(Self.walk(F.call("calculate", #"{"name":"calculate","args":{"expression":2}}"#) + Self.end,
                          constraint) == nil)
        #expect(Self.walk(Self.calculateCall + Self.end, constraint) == -1)
    }

    @Test func theFreedFunctionsGetAnOpenObject() {
        let freed = InklingAutoToolFreeArguments.namesOnly(["lookup", "find"])
        #expect(freed.map(\.name) == ["lookup", "find"])
        for tool in freed {
            guard case .object(let properties, let allowsAdditional, let nullable) = tool.parameters else {
                Issue.record("not an object"); continue
            }
            #expect(properties.isEmpty && allowsAdditional && !nullable)
        }
    }

    @Test func theSplitFreesOnlyTheFunctionsOutsideTheSubset() throws {
        let tools = try F.prepared("auto", tools: [F.weather, Self.lookup]).tools
        let split = try #require(InklingAutoToolFreeArguments.split(tools))
        #expect(split.compiled.map(\.name) == ["get_current_weather"] && split.free == ["lookup"])
        // A list that compiles, or with no tool, has nothing to split.
        #expect(InklingAutoToolFreeArguments.split(try F.prepared("auto").tools) == nil)
        #expect(InklingAutoToolFreeArguments.split([]) == nil)
    }

    @Test func theBuilderKeepsNamesOnlyWithTheSwitch() throws {
        let handle = TokenizerHandle(T())
        let prepared = try F.prepared("auto", tools: [F.weather, Self.lookup])
        #expect(prepared.compiledTools == nil)
        func build(_ freeArguments: Bool) throws -> InklingAutoToolConstraint? {
            InklingAutoToolGrammar.constraint(prepared: prepared, request: try Self.request(), tokenizer: handle,
                maxTokens: 4_096, stopTokenIDs: T.stops,
                promptTokens: T.tokens("<|message_user|><|content_text|>hi<|end_message|>"),
                logprobs: false, runsTokenConstraints: true, thoughtBudget: false, freeArguments: freeArguments)
        }
        #expect(try build(false) == nil)
        let held = try #require(try build(true))
        #expect(Self.walk(F.call("lookup", #"{"name":"lookup","args":{"email":"x"}}"#) + Self.end, held) == -1)
        #expect(Self.walk(F.call("calculate", #"{"name":"calculate","args":{"expression":"1"}}"#), held) == nil)
    }

    @Test("`DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS` is off unless an on word; its line is fixed")
    func theFreeArgumentsSwitchAndItsLine() {
        for word in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingAutoToolFreeArguments.isEnabled(word), "\(String(describing: word))")
        }
        for word in ["1", "on", "true", "yes", " YES "] {
            #expect(InklingAutoToolFreeArguments.isEnabled(word), "\(word)")
        }
        #expect(InklingAutoToolFreeArguments.environmentKey == "DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS")
        let lines = DeclineLines()
        let logger = ProviderLogger(subsystem: "test", category: "inkling-auto-tool-grammar",
                                    sink: { level, visibility, text in lines.append(level, visibility, text) })
        InklingAutoToolGrammar.servedNamesOnly(to: logger)
        let entries = lines.snapshot()
        #expect(entries.map(\.text) == [ProviderOperationalMessage.inklingAutoGrammarFreeArguments.text])
        #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
    }

    // MARK: - Functions outside the subset widened into it (`InklingAutoToolWiden`)

    /// A function no rewrite brings into the subset: a union of two types.
    static var search: [String: Any] { ["type": "function", "function": [
        "name": "search",
        "description": "Search",
        "parameters": [
            "type": "object",
            "properties": ["query": ["anyOf": [["type": "string"], ["type": "integer"]]]],
            "required": ["query"],
        ] as [String: Any],
    ] as [String: Any]] }

    static func build(_ tools: [[String: Any]], freeArguments: Bool, widens: Bool) throws -> InklingAutoToolConstraint? {
        let prepared = try F.prepared("auto", tools: tools)
        return InklingAutoToolGrammar.constraint(prepared: prepared, request: try Self.request(),
            tokenizer: TokenizerHandle(T()), maxTokens: 4_096, stopTokenIDs: T.stops,
            promptTokens: T.tokens("<|message_user|><|content_text|>hi<|end_message|>"),
            logprobs: false, runsTokenConstraints: true, thoughtBudget: false,
            freeArguments: freeArguments, widens: widens)
    }

    @Test func aWidenedFunctionKeepsItsStructureWithoutTheAssertion() throws {
        #expect(try Self.build([F.weather, Self.lookup], freeArguments: false, widens: false) == nil)
        let constraint = try #require(try Self.build([F.weather, Self.lookup], freeArguments: false, widens: true))
        // `format` is dropped: any string; the type and the required key stay held.
        #expect(Self.walk(F.call("lookup", #"{"name":"lookup","args":{"email":"not an address"}}"#) + Self.end,
                          constraint) == -1)
        for body in [#"{"name":"lookup","args":{"email":1}}"#, #"{"name":"lookup","args":{}}"#,
                     #"{"name":"lookup","args":{"email":"x","other":1}}"#] {
            #expect(Self.walk(F.call("lookup", body) + Self.end, constraint) == nil, "\(body)")
        }
        #expect(Self.walk(F.call("find", #"{"name":"find","args":{}}"#), constraint) == nil)
        #expect(Self.walk(Self.weatherCall + Self.end, constraint) == -1)
    }

    @Test func aFunctionNoRewriteWidensDeclinesUnlessFreed() throws {
        #expect(try Self.build([F.weather, Self.search], freeArguments: false, widens: true) == nil)
        let freed = try #require(try Self.build([F.weather, Self.search], freeArguments: true, widens: true))
        #expect(Self.walk(F.call("search", #"{"name":"search","args":{"query":[1,2]}}"#) + Self.end, freed) == -1)
        #expect(Self.walk(F.call("search", #"{"name":"search","args":"q"}"#) + Self.end, freed) == nil)
    }

    @Test func theSplitWidensBeforeItFrees() throws {
        let tools = try F.prepared("auto", tools: [F.weather, Self.lookup, Self.search]).tools
        let both = try #require(InklingAutoToolFreeArguments.split(tools, widens: true, freesArguments: true))
        #expect(both.compiled.map(\.name) == ["get_current_weather", "lookup"])
        #expect(both.free == ["search"] && both.widened == 1)
        let freeOnly = try #require(InklingAutoToolFreeArguments.split(tools, widens: false, freesArguments: true))
        #expect(freeOnly.free == ["lookup", "search"] && freeOnly.widened == 0)
        #expect(InklingAutoToolFreeArguments.split(tools, widens: true, freesArguments: false) == nil)
        #expect(InklingAutoToolWiden.widened(try #require(tools?[2])) == nil)
        #expect(InklingAutoToolWiden.widened(try #require(tools?[1])) != nil)
    }

    @Test("`DARKBLOOM_INKLING_AUTO_TOOL_WIDEN` is off unless an on word; its line is fixed")
    func theWidenSwitchAndItsLine() {
        for word in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingAutoToolWiden.isEnabled(word), "\(String(describing: word))")
        }
        for word in ["1", "on", "true", "yes", " YES "] {
            #expect(InklingAutoToolWiden.isEnabled(word), "\(word)")
        }
        #expect(InklingAutoToolWiden.environmentKey == "DARKBLOOM_INKLING_AUTO_TOOL_WIDEN")
        let lines = DeclineLines()
        let logger = ProviderLogger(subsystem: "test", category: "inkling-auto-tool-grammar",
                                    sink: { level, visibility, text in lines.append(level, visibility, text) })
        InklingAutoToolGrammar.servedWidened(to: logger)
        let entries = lines.snapshot()
        #expect(entries.map(\.text) == [ProviderOperationalMessage.inklingAutoGrammarWidened.text])
        #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
    }
}

/// Each reason the grammar serves a request unconstrained has its own fixed
/// public notice line, which names the reason and nothing of the request.
@Suite("Inkling 2 auto tool grammar decline lines")
struct InklingAutoToolGrammarDeclineLineTests {
    @Test func everyDeclineHasItsOwnPublicNoticeLine() {
        let lines = DeclineLines()
        let logger = ProviderLogger(subsystem: "test", category: "inkling-auto-tool-grammar",
                                    sink: { level, visibility, text in lines.append(level, visibility, text) })
        for reason in InklingAutoToolGrammar.Decline.allCases {
            #expect(InklingAutoToolGrammar.declined(reason, to: logger) == nil)
        }
        let entries = lines.snapshot()
        #expect(entries.count == InklingAutoToolGrammar.Decline.allCases.count)
        #expect(Set(entries.map(\.text)).count == entries.count)
        #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
        #expect(entries.allSatisfy { $0.text.hasPrefix("Inkling auto tool calls served unconstrained (") })
    }
}

/// The lines a test logger's sink received.
private final class DeclineLines: @unchecked Sendable {
    struct Entry {
        let level: ProviderLogLevel
        let visibility: ProviderLogVisibility
        let text: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func append(_ level: ProviderLogLevel, _ visibility: ProviderLogVisibility, _ text: String) {
        lock.lock(); defer { lock.unlock() }
        entries.append(Entry(level: level, visibility: visibility, text: text))
    }

    func snapshot() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }
}
