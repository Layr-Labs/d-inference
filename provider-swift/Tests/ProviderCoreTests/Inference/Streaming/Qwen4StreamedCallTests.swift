// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// One Qwen4-35B-A3B response on the scheduler's text path, from the caller's
/// body to the frames the client receives: the served policy, the call grammar
/// the sampler would run, the handler, the router and the server's frames. The
/// generated text is given; nothing is sampled.
struct Qwen4StreamFixture: Sendable {
    static let modelType = "qwen4_moe"
    static let model = "qwen4-35b-a3b"

    let request: OpenAIChatCompletionRequest
    var prepared: ToolChoicePromptPolicy.Prepared
    let constraint: QwenStrictToolConstraint?
    let thinking: Bool

    init(tools: String, thinking: Bool = false, maxTokens: Int? = 8_192, streams: Bool = true,
         extra: String = "") throws {
        let limit = maxTokens.map { #","max_tokens":\#($0)"# } ?? ""
        let body = #"{"model":"\#(Self.model)","messages":[{"role":"user","content":"hi"}],"stream":\#(streams)"#
            + limit + extra + #","tools":"# + tools + "}"
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
        var request = inbound.request
        request.streamToolCallDeltas = true  // set by the service itself
        if request.maxTokens == nil { request.maxTokens = 32_768 }  // resolved by the bridge
        self.request = request
        self.thinking = thinking
        let policy = try MultiModelBatchSchedulerEngine.servingToolPolicy(
            request, modelType: Self.modelType, controls: inbound.extensions.templateControls,
            allowInternalSchemaMetadata: false, glm5PairPostValidation: false)
        prepared = policy
        constraint = QwenStrictToolGrammar.constraint(
            prepared: policy, request: request, parser: .qwen35, tokenizer: StrictToolFixture.handle,
            modelType: Self.modelType, defaultMaxTokens: 32_768, stopTokenIDs: StrictToolFixture.stops,
            promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: thinking)),
            runsTokenConstraints: true)
    }

    /// With streaming on, unless a test overrides it, whatever this process's switch says.
    func delivery(_ counters: Qwen4StreamedCallCounters = .init()) -> Qwen4StreamedCallCoverage.Delivery? {
        Qwen4StreamedCallCoverage.$override.withValue(Qwen4StreamedCallCoverage.override ?? true) {
            Qwen4StreamedCallCoverage.delivery(prepared: prepared, request: request, constraint: constraint,
                                               modelType: Self.modelType, counters: counters)
        }
    }

    /// The events of a response, each call `delivery` streams leaving as fragments.
    func events(_ upstream: AsyncStream<GenerationEvent>, _ delivery: Qwen4StreamedCallCoverage.Delivery?)
        throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error>
    {
        let handler = try ToolStreamPreparation.makeHandler(request: request, prepared: prepared,
            modelType: Self.modelType, qwen4Calls: delivery?.calls)
        let tail = QwenByteTestTokenizer.prompt(thinking: thinking)
        let routing = TextOutputRouting.resolve(request: request, prepared: prepared, modelType: Self.modelType,
            toolParser: handler?.format, jsonAnswerChannelPrefix: nil, withholdsGLMOutput: false,
            glmWithholdsReasoning: false, reasoningPrefix: nil, promptReasoningPrefix: nil,
            promptThinkState: { ReasoningPromptProbe.streamingPrefix(forPromptTail: tail) })
        return try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model),
            toolHandler: handler, nativeReasoningPrefix: routing.nativeReasoningPrefix,
            preserveInnerReasoningSpans: routing.preserveInnerReasoningSpans,
            absorbStrayThinkClose: routing.absorbStrayThinkClose, qwen4Reasoning: true, qwen4Delivery: delivery)
    }

    typealias Served = NativeStreamedToolCallTests.Served

    /// The whole response to `text`, in pieces, then `end`.
    func serve(_ pieces: [String], _ delivery: Qwen4StreamedCallCoverage.Delivery?,
               end: [GenerationEvent] = [.info(promptTokens: 9, completionTokens: 30, tokensPerSecond: 0,
                                               finishReason: "stop")]) async -> Served {
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for piece in pieces { upstream.continuation.yield(.chunk(piece)) }
        for event in end { upstream.continuation.yield(event) }
        upstream.continuation.finish()
        var frames: [String] = []
        do {
            let service = MLXOpenAIService(engine: Qwen4StreamEngine(fixture: self, upstream: upstream.stream,
                                                                     delivery: delivery))
            for try await frame in try await service.streamChatCompletionFrames(request: request) { frames.append(frame) }
        } catch {
            return Served(chunks: frames.compactMap(ProviderLoop.parseStreamChunk), error: error)
        }
        return Served(chunks: frames.compactMap(ProviderLoop.parseStreamChunk), error: nil)
    }

    static func pieces(_ text: String, _ size: Int) -> [String] {
        let scalars = Array(text.unicodeScalars)
        return stride(from: 0, to: scalars.count, by: size).map { start in
            var piece = String.UnicodeScalarView()
            piece.append(contentsOf: scalars[start..<min(start + size, scalars.count)])
            return String(piece)
        }
    }

    static func frame(_ name: String, _ parameters: [(String, String)]) -> String {
        "<tool_call>\n<function=\(name)>\n"
            + parameters.map { "<parameter=\($0.0)>\n\($0.1)\n</parameter>\n" }.joined()
            + "</function>\n</tool_call>"
    }

    /// A tool list of one-line declarations.
    static func tools(_ declarations: [(name: String, parameters: String)]) -> String {
        "[" + declarations.map {
            #"{"type":"function","function":{"name":"\#($0.name)","parameters":\#($0.parameters)}}"#
        }.joined(separator: ",") + "]"
    }
}

struct Qwen4StreamEngine: MLXServerEngine {
    let fixture: Qwen4StreamFixture
    let upstream: AsyncStream<GenerationEvent>
    let delivery: Qwen4StreamedCallCoverage.Delivery?

    func availableModels() async throws -> [MLXServerModel] { [] }
    func streamChatCompletion(request: OpenAIChatCompletionRequest) async throws
        -> AsyncThrowingStream<MLXServerGenerationEvent, Error> { try fixture.events(upstream, delivery) }
    func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
    func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
    func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }
}

@Suite("Qwen4 `auto` calls stream while they are generated")
struct Qwen4StreamedCallTests {
    private typealias F = Qwen4StreamFixture
    private typealias Counters = Qwen4StreamedCallCounters

    static let edit = (name: "edit", parameters: #"{"type":"object","properties":{"path":{"type":"string"},"#
        + #""newString":{"type":"string"},"replaceAll":{"type":"boolean"},"line":{"type":"integer","minimum":0},"#
        + #""ranges":{"type":"array","items":{"type":"object","properties":{"from":{"type":"integer"},"#
        + #""scale":{"type":"number"}},"required":["from"],"additionalProperties":false}}},"#
        + #""required":["path","newString"],"additionalProperties":false}"#)
    /// Outside the covered schemas: the grammar does not hold `minLength`.
    static let search = (name: "search", parameters:
        #"{"type":"object","properties":{"pattern":{"type":"string","minLength":2}},"required":["pattern"]}"#)
    static let tools = F.tools([edit, search])

    static let content = "print(\"héllo\")\n\tif a < b && c > d: // <b>x</b> </parameter> \\n \u{1F600}\n"
    static let call = F.frame("edit", [
        ("path", "src/a.py"), ("newString", content), ("replaceAll", "true"), ("line", "12"),
        ("ranges", #"[{"from": 1, "scale": 2.50}, {"scale": 1e3, "from": -4}]"#),
    ])

    /// Calls counted with `outcome`, for `reason` or any.
    private func count(_ counters: Counters, _ outcome: Counters.Outcome, _ reason: Counters.Reason? = nil) -> UInt64 {
        counters.snapshot.filter { $0.key.outcome == outcome && (reason == nil || $0.key.reason == reason) }
            .values.reduce(0, +)
    }

    /// The one call left open, by what ended it: recorded as the response's
    /// task ends, just after its stream does.
    private func leftOpen(_ counters: Counters, _ outcome: Counters.Outcome) async throws -> Bool {
        for _ in 0..<1_000 where count(counters, outcome) == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        return count(counters, outcome) == 1
    }

    /// What a client could take for a finished call must be one: whole, valid
    /// JSON its declaration accepts. Anything else ends in an error or `length`.
    static func neverLooksComplete(_ served: Qwen4StreamFixture.Served, _ fixture: Qwen4StreamFixture) -> Bool {
        for call in served.calls {
            guard let arguments = try? JSONDecoder().decode([String: MLXLMCommon.JSONValue].self,
                                                            from: Data(call.arguments.utf8)) else {
                if served.error == nil, served.finishReason != "length" { return false }
                continue
            }
            let whole = ToolCall(function: .init(name: call.name ?? "", arguments: arguments))
            guard case .pass = ToolCallSchemaGuard.check(whole, prepared: fixture.prepared, modelType: F.modelType)
            else { return false }
        }
        return true
    }

    // MARK: - The call

    @Test(arguments: [1, 3, 7, 100_000], [false, true])
    func aStreamedCallIsTheCallThatWasHeldBefore(size: Int, thinking: Bool) async throws {
        let fixture = try F(tools: Self.tools, thinking: thinking)
        let text = (thinking ? "Let me edit <tool_call> it.</think>\n\n" : "") + "Editing.\n" + Self.call
        let counters = Counters()
        let streamed = await fixture.serve(F.pieces(text, size), fixture.delivery(counters))
        let held = await fixture.serve(F.pieces(text, size), .holds(.switchedOff))
        #expect(streamed.error == nil && held.error == nil)
        #expect(held.toolDeltas.count == 1)
        #expect(streamed.toolDeltas.count > 1)
        #expect(streamed.calls.count == 1 && held.calls.count == 1)
        #expect(streamed.calls.first?.name == "edit")
        #expect(streamed.calls.first?.arguments.utf8.elementsEqual(held.calls.first?.arguments.utf8 ?? "".utf8) == true)
        #expect(streamed.content == held.content && streamed.reasoning == held.reasoning)
        #expect(streamed.finishReason == "tool_calls" && held.finishReason == "tool_calls")
        #expect(count(counters, .streamed) == 1)
    }

    @Test func theNameAndArgumentsLeaveBeforeTheCallCloses() async throws {
        let fixture = try F(tools: Self.tools)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        let service = MLXOpenAIService(engine: Qwen4StreamEngine(fixture: fixture, upstream: upstream.stream,
                                                                 delivery: fixture.delivery()))
        let log = NativeFrameLog()
        let frames = try await service.streamChatCompletionFrames(request: fixture.request)
        let reader = Task { for try await frame in frames { await log.append(frame) } }
        for piece in F.pieces(String(Self.call.prefix(60)), 1) { upstream.continuation.yield(.chunk(piece)) }
        var arguments = ""
        for _ in 0..<400 where arguments.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
            arguments = await log.frames.compactMap(ProviderLoop.parseStreamChunk).flatMap { $0.toolCallsDelta ?? [] }
                .compactMap { $0.function?.arguments }.joined()
        }
        #expect(arguments.hasPrefix(#"{"path":"#), "arguments must leave while the call is generated: \(arguments)")
        for piece in F.pieces(String(Self.call.dropFirst(60)), 1) { upstream.continuation.yield(.chunk(piece)) }
        upstream.continuation.yield(.info(promptTokens: 1, completionTokens: 1, tokensPerSecond: 0, finishReason: "stop"))
        upstream.continuation.finish()
        try await reader.value
    }

    @Test func aToolOutsideTheCoveredSchemasLeavesWholeBesideOneThatStreams() async throws {
        let fixture = try F(tools: Self.tools)
        let counters = Counters()
        let text = Self.call + "\n" + F.frame("search", [("pattern", "abc")])
        let served = await fixture.serve(F.pieces(text, 1), fixture.delivery(counters))
        #expect(served.error == nil && served.calls.map(\.name) == ["edit", "search"])
        #expect(served.calls.last?.arguments == #"{"pattern":"abc"}"#)
        #expect(served.toolDeltas.filter { $0.index == 1 }.count == 1)
        #expect(count(counters, .streamed) == 1 && count(counters, .held, .schema) == 1)
    }

    /// A held call that breaks its schema never leaves. Once anything has left
    /// it is dropped and counted: a streamed call or, when every call is held,
    /// text such as the line break Qwen4 writes between two calls. With nothing
    /// sent the whole response is refused and can be served again.
    @Test(arguments: ["\n", ""])
    func aHeldCallThatFailsIsDroppedOnceAnythingHasLeft(between: String) async throws {
        let model = "qwen4-dropped-call-test-\(between.count)"
        var fixture = try F(tools: Self.tools)
        fixture.prepared.guardModelID = model
        let counted = { (action: ToolCallSchemaGuard.Action) in
            ToolCallSchemaCounters.shared.snapshot.filter { $0.key.model == model && $0.key.action == action }
                .values.reduce(0, +)
        }
        let text = F.pieces(Self.call + between + F.frame("search", [("pattern", "a")]), 1)
        let streamed = await fixture.serve(text, fixture.delivery())
        #expect(streamed.error == nil && streamed.finishReason == "tool_calls" && streamed.content == between)
        #expect(streamed.calls.map(\.name) == ["edit"])
        #expect(counted(.dropped) == 1 && counted(.refused) == 0)
        // Without a delivery (as before streaming) and switched off: the same.
        let held: [Qwen4StreamedCallCoverage.Delivery?] = [nil, .holds(.switchedOff)]
        for (earlier, delivery) in held.enumerated() {
            let whole = await fixture.serve(text, delivery)
            #expect(whole.content == between)
            if between.isEmpty {
                #expect(whole.check == .schema && whole.toolDeltas.isEmpty)
                #expect(counted(.dropped) == 1 && counted(.refused) == earlier + 1)
            } else {
                #expect(whole.error == nil && whole.finishReason == "tool_calls")
                #expect(whole.calls.map(\.name) == ["edit"])
                #expect(whole.calls.first?.arguments == streamed.calls.first?.arguments)
                #expect(counted(.dropped) == earlier + 2 && counted(.refused) == 0)
            }
        }
    }

    // MARK: - Every way a call can end early

    /// The token limit, after every character of the response.
    @Test(arguments: [false, true])
    func aCallTheTokenLimitCutsIsLeftOpenAndEndsAsLength(second: Bool) async throws {
        let fixture = try F(tools: Self.tools)
        let short = F.frame("edit", [("path", "a"), ("newString", "b\"c"), ("line", "3")])
        let text = second ? short + "\n" + short : short
        let whole = await fixture.serve([text], .holds(.switchedOff))
        let expected = try #require(whole.calls.first?.arguments)
        let characters = F.pieces(text, 1)
        for cut in 0...characters.count {
            let counters = Counters()
            let served = await fixture.serve(Array(characters.prefix(cut)), fixture.delivery(counters),
                end: [.info(promptTokens: 9, completionTokens: cut, tokensPerSecond: 0, finishReason: "length")])
            #expect(served.error == nil, "cut \(cut)")
            #expect(Self.neverLooksComplete(served, fixture), "cut \(cut)")
            let complete = served.calls.filter { $0.arguments == expected }.count
            #expect(served.calls.allSatisfy { expected.hasPrefix($0.arguments) }, "cut \(cut)")
            if served.calls.count > complete {
                #expect(served.finishReason == "length", "cut \(cut)")
                #expect(try await leftOpen(counters, .cut), "cut \(cut)")
            }
        }
    }

    /// The engine fails, its stream just ends, or it reports a normal end
    /// inside the call (a cancelled row does), after every character.
    @Test(arguments: [
        [GenerationEvent.terminal(cause: .engineError, message: "x", promptTokens: 1, completionTokens: 1)],
        [.error("engine stopped")], [],
        [.info(promptTokens: 1, completionTokens: 1, tokensPerSecond: 0, finishReason: nil)],
        [.info(promptTokens: 1, completionTokens: 1, tokensPerSecond: 0, finishReason: "stop")],
    ])
    func aFailureInsideACallEndsInAnError(end: [GenerationEvent]) async throws {
        let fixture = try F(tools: Self.tools)
        let text = F.frame("edit", [("path", "a"), ("newString", "b")])
        let characters = F.pieces(text, 1)
        let named = try #require(text.range(of: "edit>")).upperBound
        for cut in text.distance(from: text.startIndex, to: named)..<(characters.count - "</function>\n</tool_call>".count) {
            let counters = Counters()
            let served = await fixture.serve(Array(characters.prefix(cut)), fixture.delivery(counters), end: end)
            #expect(served.calls.count == 1, "cut \(cut)")
            #expect(served.error != nil && served.finishReason == nil, "cut \(cut)")
            #expect((try? JSONSerialization.jsonObject(with: Data((served.calls.first?.arguments ?? "").utf8))) == nil,
                    "cut \(cut)")
            #expect(try await leftOpen(counters, .interrupted), "cut \(cut)")
            #expect(count(counters, .streamed) == 0, "cut \(cut)")
        }
    }

    /// The client leaves inside a call: what it had read never ends the call.
    @Test func aCancelInsideACallNeverFinishesIt() async throws {
        let fixture = try F(tools: Self.tools)
        let counters = Counters()
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        let service = MLXOpenAIService(engine: Qwen4StreamEngine(fixture: fixture, upstream: upstream.stream,
                                                                 delivery: fixture.delivery(counters)))
        let log = NativeFrameLog()
        let frames = try await service.streamChatCompletionFrames(request: fixture.request)
        let reader = Task { for try await frame in frames { await log.append(frame) } }
        for piece in F.pieces(String(Self.call.prefix(70)), 1) { upstream.continuation.yield(.chunk(piece)) }
        #expect(await log.waitForToolFrame())
        reader.cancel()
        _ = await reader.result
        #expect(try await leftOpen(counters, .cancelled))
        let chunks = await log.frames.compactMap(ProviderLoop.parseStreamChunk)
        #expect(!chunks.contains { $0.finishReason != nil })
        #expect(count(counters, .streamed) == 0)
    }

    /// A covered tool whose finished call still fails its check (a gap in the
    /// covered schemas, made here by covering a tool that is not): the end of
    /// the call never leaves, and the response fails.
    @Test func aFailedCheckAfterTheCallStartedEndsInAnErrorWithoutItsEnd() async throws {
        let fixture = try F(tools: Self.tools)
        let counters = Counters()
        let calls = Qwen4StreamedCalls(covered: ["search"], replay: try #require(fixture.constraint).replay(),
                                       model: F.model, counters: counters)
        let served = await fixture.serve(F.pieces(F.frame("search", [("pattern", "a")]), 1), .streams(calls))
        #expect(served.calls.first?.name == "search")
        #expect(served.calls.first?.arguments == #"{"pattern":"a""#)
        #expect(served.error != nil && served.finishReason == nil)
        #expect(served.check == .schema)
        #expect(count(counters, .failed, .schema) == 1 && count(counters, .streamed) == 0)
    }

    // MARK: - Frames the grammar did not hold

    /// The channel splitter removes `</think>`, and the parser joins the marker.
    static let spliced = "<tool_</think>call>"

    /// Neither frame is one the grammar held, and both break the schema: the
    /// call is checked whole and refused, and none of it ever leaves.
    @Test(arguments: [
        Qwen4StreamFixture.frame("edit", [("path", "a"), ("newString", "b"), ("line", "oops")])
            .replacingOccurrences(of: "<tool_call>", with: Qwen4StreamedCallTests.spliced),
        // The parser's JSON dialect, which the grammar never writes.
        #"<tool_call>{"name":"edit","arguments":{"path":"a","newString":"b","line":-1}}</tool_call>"#,
    ])
    func aFrameTheGrammarNeverHeldIsCheckedWhole(text: String) async throws {
        let fixture = try F(tools: Self.tools)
        for size in [1, 5, 100_000] {
            let counters = Counters()
            let served = await fixture.serve(F.pieces(text, size), fixture.delivery(counters))
            #expect(served.error != nil && served.toolDeltas.isEmpty, "\(size)")
            #expect(count(counters, .streamed) == 0 && count(counters, .failed) == 0, "\(size)")
        }
    }

    /// A key the grammar would never write, after a name that streamed (as an
    /// unconstrained row could): nothing of it leaves, and the response fails.
    @Test(arguments: [1, 5])
    func aCallThatLeavesTheGrammarAfterItStartedFails(size: Int) async throws {
        let fixture = try F(tools: Self.tools)
        let counters = Counters()
        let served = await fixture.serve(F.pieces(F.frame("edit", [("path", "a"), ("nope", "b")]), size),
                                         fixture.delivery(counters))
        #expect(served.calls.map(\.name) == ["edit"] && served.calls.first?.arguments.contains("nope") == false)
        #expect(served.error != nil && served.finishReason == nil && Self.neverLooksComplete(served, fixture))
        #expect(count(counters, .failed) == 1 && count(counters, .streamed) == 0)
    }

    /// A spliced frame before a sound one, together or apart: the first is
    /// checked whole, and the second streams under its own admission.
    @Test(arguments: [1, 7, 100_000])
    func aSplicedFrameNeverTakesTheNextCallsAdmission(size: Int) async throws {
        let fixture = try F(tools: Self.tools)
        let counters = Counters()
        let first = F.frame("edit", [("path", "one"), ("newString", "b")])
            .replacingOccurrences(of: "<tool_call>", with: Self.spliced)
        let second = F.frame("edit", [("path", "two"), ("newString", "b")])
        let served = await fixture.serve(F.pieces(first + "\n" + second, size), fixture.delivery(counters))
        #expect(served.error == nil && Self.neverLooksComplete(served, fixture))
        #expect(served.calls.map(\.arguments) == [#"{"path":"one","newString":"b"}"#, #"{"path":"two","newString":"b"}"#])
        #expect(served.toolDeltas.filter { $0.index == 0 }.count == 1)
        #expect(served.toolDeltas.filter { $0.index == 1 }.count > 1)
        #expect(count(counters, .held, .frame) == 1 && count(counters, .streamed) == 1)
    }

    /// A finished call whose events a later refusal in the same piece of text
    /// discards never left, so it is not counted as streamed.
    @Test func aCallWhoseEndNeverLeftIsNotCountedAsStreamed() async throws {
        let fixture = try F(tools: Self.tools)
        let counters = Counters()
        let text = Self.call + "\n" + F.frame("search", [("pattern", "a")])
        let served = await fixture.serve([text], fixture.delivery(counters))
        #expect(served.error != nil && served.toolDeltas.isEmpty)
        #expect(try await leftOpen(counters, .interrupted))
        #expect(count(counters, .streamed) == 0 && count(counters, .held) == 0)
    }

    /// A name that Swift compares equal to a declared one but is other bytes.
    @Test func aNameOfOtherBytesIsNotADeclaredOne() throws {
        let tools = F.tools([("K", #"{"type":"object","properties":{"a":{"type":"string"}}}"#)])
        let fixture = try F(tools: tools)
        let calls = try #require(fixture.delivery()?.calls)
        var text = "<tool_call>\n<function=K>\n"[...]
        #expect(calls.read(&text) == "<tool_call>")
        #expect(!calls.admits(name: "K"), "nothing is named yet")
        _ = calls.read(&text)
        #expect(!calls.admits(name: "\u{212A}"))
        #expect(!calls.admits(name: "K"), "the grammar's call was already matched to a frame")
        var next = "<parameter=a>\nx\n</parameter>\n</function>\n</tool_call><tool_call>\n<function=K>\n"[...]
        while !next.isEmpty { _ = calls.read(&next) }
        #expect(calls.admits(name: "K"))
    }

    // MARK: - When calls are held

    @Test func requestsThatKeepWholeCalls() async throws {
        func reason(_ fixture: F) -> Counters.Reason? {
            if case .holds(let reason)? = fixture.delivery() { return reason }
            return nil
        }
        #expect(reason(try F(tools: Self.tools)) == nil)
        #expect(reason(try F(tools: Self.tools, maxTokens: nil)) == nil)
        #expect(reason(try F(tools: Self.tools, maxTokens: 4_096)) == nil)
        #expect(reason(try F(tools: Self.tools, maxTokens: 4_095)) == .shortOutputLimit)
        #expect(reason(try F(tools: Self.tools, streams: false)) == .clientDoesNotStream)
        #expect(reason(try F(tools: Self.tools, extra: #","stop":["END"]"#)) == .clientStops)
        #expect(reason(try F(tools: Self.tools, extra: #","stop":[]"#)) == nil)
        #expect(reason(try F(tools: Self.tools, extra: #","tool_choice":"required""#)) == .forcedChoice)
        #expect(reason(try F(tools: F.tools([Self.search]))) == .schema)
        let fixture = try F(tools: Self.tools)
        Qwen4StreamedCallCoverage.$override.withValue(false) { #expect(reason(fixture) == .switchedOff) }
        ToolCallSchemaGuard.$enabled.withValue(false) { #expect(reason(fixture) == .switchedOff) }
        func delivery(_ change: (inout ToolChoicePromptPolicy.Prepared) -> Void,
                      constraint: QwenStrictToolConstraint?, modelType: String? = F.modelType)
            -> Qwen4StreamedCallCoverage.Delivery? {
            var prepared = fixture.prepared
            change(&prepared)
            return Qwen4StreamedCallCoverage.$override.withValue(true) {
                Qwen4StreamedCallCoverage.delivery(prepared: prepared, request: fixture.request,
                    constraint: constraint, modelType: modelType)
            }
        }
        if case .holds(let reason)? = delivery({ $0.declaredTools = nil }, constraint: fixture.constraint) {
            #expect(reason == .noDeclarations)
        } else { Issue.record("streamed without the caller's declarations") }
        if case .holds(let reason)? = delivery({ _ in }, constraint: nil) {
            #expect(reason == .noGrammar)
        } else { Issue.record("streamed without a grammar") }
        for other in ["qwen3_5_moe", "gemma4", " qwen4_moe", "QWEN4_MOE", nil] as [String?] {
            #expect(delivery({ _ in }, constraint: fixture.constraint, modelType: other) == nil)
        }
    }

    @Test func theSwitchIsAReviewedQwen4KillSwitchAnInstalledServiceCarries() {
        let key = Qwen4StreamedCallCoverage.environmentKey
        #expect(key == "DARKBLOOM_QWEN4_STREAM_TOOL_CALLS")
        for (raw, on) in [(nil, true), ("", true), ("1", true), ("0", false), (" OFF ", false), ("false", false),
                          ("no", false)] as [(String?, Bool)] {
            #expect(Qwen4StreamedCallCoverage.isEnabled(environment: raw.map { [key: $0] } ?? [:]) == on)
        }
        #expect(Qwen4KillSwitches.byKey[key]?.restore == .offWord)
        #expect(Qwen4KillSwitches.byKey[key]?.changesCapacity == false)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "off"])[key] == "off")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == nil)
    }

    @Test func theCountsHoldOnlyFixedLabels() {
        let counters = Counters()
        counters.record(model: "m\"1", outcome: .held, reason: .schema)
        counters.record(model: "m\"1", outcome: .held, reason: .schema)
        #expect(counters.prometheusMetrics.contains(
            #"darkbloom_qwen4_tool_calls_total{model="m\"1",outcome="held",reason="schema"} 2"#))
    }
}
