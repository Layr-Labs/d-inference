// Copyright © 2026 Eigen Labs.

import Foundation
import Hummingbird
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B wrote a literal `<think>` in an answer about the tag, and the
/// native channel splitter opened a thought there: the tag and the rest of the
/// answer went to `reasoning_content`, and their logprobs were lost. A thought
/// opens only from the prompt or before any other output (framing whitespace
/// and a stray `</think>` aside); after answer text or a call frame the tag is
/// the answer's, and so is every think marker after it. The readers of the
/// same output agree: the splitter (content and reasoning), the logprob
/// filter, the bridge's token-id reasoning count and the loop guard
/// (`GenerationLoopExitThinkingTests`).
@Suite("A `<think>` the answer writes stays answer text")
struct ThinkMarkerInAnswerTests {
    // MARK: - The splitter

    /// Qwen4's splitter as the router builds it (`NativeToolStreamRouter`):
    /// `frames` with a tool handler.
    static func split(_ text: String, prefix: String = "<think></think>", frames: Bool = false,
                      width: Int) -> (content: String, reasoning: String) {
        var splitter = NativeChannelSplitter(prefix: prefix, protectToolFrames: frames, qwenStructuredFrames: frames,
            preserveInnerReasoningSpans: true, absorbStrayThinkClose: true)
        var pieces: [ParsedReasoning] = []
        let characters = Array(text)
        for start in stride(from: 0, to: characters.count, by: width) {
            pieces += splitter.parse(String(characters[start..<min(characters.count, start + width)]))
        }
        pieces += splitter.finish()
        return (pieces.map(\.content).joined(), pieces.compactMap(\.reasoningContent).joined())
    }

    static let widths = [1, 2, 3, 7, 4096]

    static let call = "<tool_call>\n<function=weather>\n<parameter=city>\n<think>Paris\n</parameter>\n</function>\n</tool_call>"

    /// After answer text the tag is text, byte for byte, and so is every think
    /// marker after it. A stray close before the tag is still absorbed.
    @Test func theSplitterKeepsTheAnswersTag() {
        let cases: [(text: String, content: String)] = [
            ("Wrap it in `<think>` tags.", "Wrap it in `<think>` tags."),
            ("Use `<think>`, close with `</think>`, then `<think>` again.",
             "Use `<think>`, close with `</think>`, then `<think>` again."),
            ("Answer.</think> Then `<think>`.", "Answer. Then `<think>`."),
            // A call frame starts the answer too: a `<think>` in or after it is text.
            (Self.call + "\n<think>x</think>y", Self.call + "\n<think>x</think>y"),
        ]
        for item in cases {
            for frames in [false, true] {
                for width in Self.widths {
                    let out = Self.split(item.text, frames: frames, width: width)
                    let label = "\(item.text.debugDescription) frames \(frames) width \(width)"
                    #expect(out.content == item.content, "\(label): \(out.content.debugDescription)")
                    #expect(out.reasoning.isEmpty, "\(label): \(out.reasoning.debugDescription)")
                }
            }
        }
    }

    /// Where a thought could open before, it still opens: at the start, after
    /// framing whitespace or a stray close, from the prompt, and again after a
    /// thought that opened.
    @Test func aThoughtStillOpensWhereOneCan() {
        let cases: [(prefix: String, text: String, content: String, reasoning: String)] = [
            ("<think></think>", "<think>plan</think>Answer", "Answer", "plan"),
            ("<think></think>", "\n\n<think>plan</think>Answer", "\n\nAnswer", "plan"),
            ("<think></think>", " \t\n<think>plan</think>Answer", " \t\nAnswer", "plan"),
            ("<think></think>", "</think>\n<think>plan</think>Answer", "\nAnswer", "plan"),
            ("<think></think>", "<think>plan</think>Answer <think>more</think>.", "Answer .", "planmore"),
            ("<think>", "plan</think>Answer <think>more</think>.", "Answer .", "planmore"),
        ]
        for item in cases {
            for frames in [false, true] {
                for width in Self.widths {
                    let out = Self.split(item.text, prefix: item.prefix, frames: frames, width: width)
                    let label = "\(item.text.debugDescription) frames \(frames) width \(width)"
                    #expect(out.content == item.content, "\(label): \(out.content.debugDescription)")
                    #expect(out.reasoning == item.reasoning, "\(label): \(out.reasoning.debugDescription)")
                }
            }
        }
    }

    // MARK: - The token readers

    static func entry(_ token: String) -> SSETokenLogprob {
        SSETokenLogprob(token: token, logprob: -1, bytes: Array(token.utf8).map(Int.init), topLogprobs: [])
    }

    /// The entries the logprob filter releases, one token at a time.
    static func visible(_ tokens: [String], startsInThought: Bool = false) -> [String] {
        var filter = WithheldReasoningLogprobsFilter(startsInThought: startsInThought)
        return tokens.flatMap { filter.visible([Self.entry($0)]) }.map(\.token)
    }

    /// Framing whitespace before a thought decides nothing (before, the
    /// thought's entries reached the client); after answer text every entry is
    /// the answer's.
    @Test func theLogprobFilterReadsTheOutputAsTheSplitterDoes() {
        #expect(Self.visible(["\n\n", "<think>", "plan", "</think>", "Answer"]) == ["\n\n", "Answer"])
        #expect(Self.visible([" \t", "\r\n", "<th", "ink>", "plan", "</think>", "A"]) == [" \t", "\r\n", "A"])
        // An entry that spells the marker's start with the whitespace is the marker's.
        #expect(Self.visible(["\n<", "think>", "plan", "</think>", "A"]) == ["A"])
        for answer in [
            ["Use", " `", "<", "th", "ink>", "`", " and", " `", "</think>", "`", "."],
            ["\n", "Use", " `", "<think>", "`", "."],
            ["\n A", "<think>", "x"],
        ] {
            #expect(Self.visible(answer) == answer, "\(answer)")
        }
        #expect(Self.visible(["plan", "</think>", "A"], startsInThought: true) == ["A"])
    }

    /// The bridge's token-id count (`ReasoningSpanCounter`) reads the atomic
    /// markers as the splitter reads their text.
    @Test func theTokenIdCountReadsTheTagAsTheSplitterDoes() throws {
        let tokenizer = QwenByteTestTokenizer()
        let closed = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false))
        let open = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: true))
        func count(_ output: String, prompt: [Int]) throws -> Int {
            var counter = try #require(ReasoningSpanCounter(tokenizer: tokenizer, promptTokens: prompt))
            counter.observe(QwenByteTestTokenizer.tokens(output) + [248_046], stopTokenIds: [248_046]) { id in
                ToolChoiceEnforcementPolicy.isFramingWhitespace(tokenizer.decode(tokenIds: [id], skipSpecialTokens: false))
            }
            return counter.count
        }
        let cases: [(output: String, prompt: [Int], count: Int)] = [
            ("Wrap it in `<think>` tags.", closed, 0),
            ("Use `<think>`, then `</think>` and <think>more</think>.", closed, 0),
            ("<think>plan</think>Answer", closed, 4),
            ("\n\n<think>plan</think>Answer", closed, 4),
            (" \t\r\n<think>ab</think>", closed, 2),
            ("</think>\n<think>ab</think>Answer", closed, 2),
            ("<think>ab</think>Answer <think>cde</think>.", closed, 5),
            ("ab</think>Answer <think>cde</think>.", open, 5),
        ]
        for item in cases {
            #expect(try count(item.output, prompt: item.prompt) == item.count, "\(item.output.debugDescription)")
        }
    }
}

#if DEBUG
/// The same output through the production path: the scheduler's forwarding
/// body (splitter, tool handler, logprob filter), the service's Chat encoders,
/// and the local API's usage decoration.
extension ThinkMarkerInAnswerTests {
    typealias Responder = LocalChatUploadResponder<RouterResponder<BasicRequestContext>>

    struct Served {
        var content = ""
        var reasoning = ""
        var calls: [String] = []
        var arguments = ""
        var finish: String?
        /// The tokens of the logprob entries the client receives.
        var entries: [String] = []
        var reasoningTokens: Int?
        var error: (any Error)?
    }

    static let tool = #"[{"type":"function","function":{"name":"weather","parameters":{"type":"object","#
        + #""properties":{"city":{"type":"string"}}}}}]"#

    /// Counts a text's scalars: any reasoning counts above zero.
    static let countTokens: @Sendable (String) -> Int = { $0.unicodeScalars.count }

    /// `tokens` one per engine delta, each after its logprob entry, then
    /// `finish`, served to a Qwen4-35B-A3B request that asks for logprobs, as
    /// a Chat stream (`streams`) or a collected Chat response. `thinking`: the
    /// prompt opened the thought; otherwise it closed one (`<think></think>`).
    static func serve(_ tokens: [String], finish: String, streams: Bool, thinking: Bool = false,
                      tools: Bool = false) async throws -> Served {
        let declared: [OpenAITool]? = try tools ? JSONDecoder().decode([OpenAITool].self, from: Data(Self.tool.utf8)) : nil
        let request = OpenAIChatCompletionRequest(
            model: Qwen4ModelIdentity.qwen4MoERegistryModelID, messages: [.init(role: .user, content: .text("Hi"))],
            tools: declared, reasoningParser: .qwen3, stream: streams, maxTokens: 64,
            streamOptions: .init(includeUsage: true))
        let service = MLXOpenAIService(engine: ScriptedThinkEngine(tokens: tokens, finish: finish,
            modelType: "qwen4_moe", nativePrefix: thinking ? "<think>" : "<think></think>"))
        if streams { return await Self.streamed(service, request) }
        return await Self.collected(service, request)
    }

    static func streamed(_ service: MLXOpenAIService, _ request: OpenAIChatCompletionRequest) async -> Served {
        var served = Served()
        do {
            let frames = try await service.streamChatCompletionFrames(request: request)
            for try await frame in Responder.decorating(frames, countTokens: Self.countTokens) {
                if let object = ClusterAPIDecorationTests.payload(frame) {
                    let choice = (object["choices"] as? [[String: Any]])?.first
                    let logprobs = (choice?["logprobs"] as? [String: Any])?["content"] as? [[String: Any]]
                    served.entries += (logprobs ?? []).compactMap { $0["token"] as? String }
                    let usage = object["usage"] as? [String: Any]
                    if let count = (usage?["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int {
                        served.reasoningTokens = count
                    }
                }
                guard let chunk = ProviderLoop.parseStreamChunk(frame) else { continue }
                served.content += chunk.contentDelta ?? ""
                served.reasoning += chunk.reasoningDelta ?? ""
                served.calls += (chunk.toolCallsDelta ?? []).compactMap { $0.function?.name }
                served.arguments += (chunk.toolCallsDelta ?? []).compactMap { $0.function?.arguments }.joined()
                if let reason = chunk.finishReason { served.finish = reason }
            }
        } catch { served.error = error }
        return served
    }

    static func collected(_ service: MLXOpenAIService, _ request: OpenAIChatCompletionRequest) async -> Served {
        var served = Served()
        do {
            let response = try await service.createChatCompletion(request: request)
            guard let choice = response.choices.first else { return served }
            served.content = choice.message.content.text
            served.reasoning = choice.message.reasoningContent ?? ""
            served.calls = choice.message.toolCalls?.map(\.function.name) ?? []
            served.arguments = choice.message.toolCalls?.map(\.function.arguments).joined() ?? ""
            served.finish = choice.finishReason
            served.entries = choice.logprobs?.content.map(\.token) ?? []
            if let bytes = try Responder.decoratedJSON(response, countTokens: Self.countTokens),
               let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
                let usage = object["usage"] as? [String: Any]
                served.reasoningTokens = (usage?["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int
            }
        } catch { served.error = error }
        return served
    }

    static let finishes = ["length", "stop"]

    /// SPEED's shape: answer text, then the tag whole or as the model sampled
    /// it (` \`<` + `think>`, or `<`, `th`, `ink>`), and a close after it.
    static let answers: [[String]] = [
        ["Wrap", " it", " in", " `", "<think>", "`", " tags", "."],
        ["Wrap", " it", " in", " `", "<", "th", "ink>", "`", " tags", "."],
        ["Wrap", " it", " in", " `<", "think>", "`", " tags", "."],
        ["Use", " `", "<think>", "`", " then", " `", "</think>", "`", "."],
        ["Use", " `", "<", "th", "ink>", "`", " then", " `", "</", "think", ">", "`", "."],
    ]

    /// The tag and everything after it are content, byte for byte; no
    /// reasoning, `reasoning_tokens` 0, and one logprob entry per token, joining
    /// to the content.
    @Test(arguments: answers, finishes)
    func theAnswerKeepsItsTagOnEveryChannel(tokens: [String], finish: String) async throws {
        for streams in [true, false] {
            let served = try await Self.serve(tokens, finish: finish, streams: streams)
            let label = "\(tokens) \(finish) streams \(streams)"
            #expect(served.error == nil, "\(label): \(String(describing: served.error))")
            #expect(served.content == tokens.joined(), "\(label): \(served.content.debugDescription)")
            #expect(served.reasoning.isEmpty, "\(label): \(served.reasoning.debugDescription)")
            #expect(served.entries == tokens, "\(label): \(served.entries)")
            #expect(served.reasoningTokens == 0, "\(label)")
            #expect(served.finish == finish, "\(label)")
        }
    }

    struct Kept: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let tokens: [String]
        /// The prompt opened the thought.
        var thinking = false
        let content: String
        let reasoning: String
        /// The logprob entries' text, when this change decides them.
        var entries: String?
    }

    static let kept: [Kept] = [
        Kept(testDescription: "a `<think>` that starts the output opens a thought",
             tokens: ["<think>", "Plan", ".", "</think>", "Answer", "."], content: "Answer.", reasoning: "Plan.",
             entries: "Answer."),
        Kept(testDescription: "framing whitespace, then `<think>`, opens a thought",
             tokens: ["\n\n", "<think>", "Plan", ".", "</think>", "Answer", "."], content: "\n\nAnswer.",
             reasoning: "Plan.", entries: "\n\nAnswer."),
        Kept(testDescription: "a thinking prompt's thought",
             tokens: ["Plan", ".", "</think>", "Answer", "."], thinking: true, content: "Answer.", reasoning: "Plan.",
             entries: "Answer."),
        Kept(testDescription: "after a prompt's thought, a `<think>` reopens one",
             tokens: ["Plan", "</think>", "Answer", " ", "<think>", "More", "</think>", "."], thinking: true,
             content: "Answer .", reasoning: "PlanMore"),
        Kept(testDescription: "after the output's thought, a `<think>` reopens one",
             tokens: ["<think>", "Plan", "</think>", "Answer", " ", "<think>", "More", "</think>", "."],
             content: "Answer .", reasoning: "PlanMore"),
        Kept(testDescription: "a stray `</think>` is still absorbed",
             tokens: ["Answer", ".", "</think>", " Done", "."], content: "Answer. Done.", reasoning: ""),
        Kept(testDescription: "a stray `</think>`, then `<think>`, still opens a thought",
             tokens: ["</think>", "<think>", "Plan", "</think>", "Answer"], content: "Answer", reasoning: "Plan"),
    ]

    @Test(arguments: kept, finishes)
    func whereAThoughtCouldOpenItStillDoes(item: Kept, finish: String) async throws {
        for streams in [true, false] {
            let served = try await Self.serve(item.tokens, finish: finish, streams: streams, thinking: item.thinking)
            let label = "\(item.testDescription) \(finish) streams \(streams)"
            #expect(served.error == nil, "\(label): \(String(describing: served.error))")
            #expect(served.content == item.content, "\(label): \(served.content.debugDescription)")
            #expect(served.reasoning == item.reasoning, "\(label): \(served.reasoning.debugDescription)")
            let counted = (served.reasoningTokens ?? -1) > 0
            #expect(counted == !item.reasoning.isEmpty, "\(label): \(String(describing: served.reasoningTokens))")
            if let entries = item.entries {
                #expect(served.entries.joined() == entries, "\(label): \(served.entries)")
            }
        }
    }

    /// Call frames are unchanged: a call after the answer's tag is still a
    /// call, and a `<think>` in a call's argument is the argument's text.
    @Test(arguments: finishes)
    func callFramesAreUnchanged(finish: String) async throws {
        for streams in [true, false] {
            let after = try await Self.serve(["Use", " `", "<think>", "`", ".\n", Self.call], finish: finish,
                streams: streams, tools: true)
            #expect(after.error == nil, "streams \(streams): \(String(describing: after.error))")
            #expect(after.content.hasPrefix("Use `<think>`."), "streams \(streams): \(after.content.debugDescription)")
            #expect(after.calls == ["weather"] && after.reasoning.isEmpty, "streams \(streams)")
            let inside = try await Self.serve([Self.call], finish: finish, streams: streams, tools: true)
            #expect(inside.error == nil, "streams \(streams): \(String(describing: inside.error))")
            #expect(inside.calls == ["weather"] && inside.reasoning.isEmpty, "streams \(streams)")
            #expect(inside.arguments.contains("<think>Paris"), "streams \(streams): \(inside.arguments)")
        }
    }
}

/// The production prompt policy, parser resolution and forwarder for one
/// model over a scripted engine row: each token's logprob entry, then the
/// token as one delta, then the engine's finish. Splitter options and the
/// logprob filter are the scheduler's for the model.
private struct ScriptedThinkEngine: MLXServerEngine {
    let tokens: [String]
    let finish: String
    let modelType: String
    let nativePrefix: String?

    func availableModels() async throws -> [MLXServerModel] { [] }

    func streamChatCompletion(
        request: OpenAIChatCompletionRequest
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: modelType, streamToolCalls: true)
        let context = ChatTemplateFixContext(modelId: request.model, modelType: modelType)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for token in tokens {
            upstream.continuation.yield(.logprobs([ThinkMarkerInAnswerTests.entry(token)]))
            upstream.continuation.yield(.chunk(token))
        }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: tokens.count, tokensPerSecond: 0,
            finishReason: finish))
        upstream.continuation.finish()
        let engine = MultiModelBatchSchedulerEngine(registryProvider: { [:] },
            engineV2Logprobs: EngineV2LogprobsPlumbing(topLogprobs: 0))
        return try engine._testMakeEventStream(
            upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model),
            toolHandler: handler, nativeReasoningPrefix: nativePrefix,
            preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(context),
            absorbStrayThinkClose: ToolChoiceEnforcementPolicy.absorbsStrayThinkClose(context),
            thinkSpanReasoning: MultiModelBatchSchedulerEngine.returnedThoughtSpanReasoning(
                modelType: modelType, parser: request.reasoningParser))
    }

    func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
    func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
    func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }
}
#endif
