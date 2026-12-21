// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

#if DEBUG
/// Text a stream parser holds back as a possible tag start (`<`, `</`,
/// `<tool_c`, `</thi`) and that never became a tag is generated output: when
/// generation ends there, at the token limit (`length`) or at a stop, it
/// leaves on the channel it would have gone to, content or reasoning, through
/// a Chat stream and a collected Chat response alike. A complete tag is still
/// a tag, a call frame the cut left open is still dropped, and a forced choice
/// still answers with calls only.
@Suite("Tag prefixes held at the end of generation")
struct HeldTagPrefixAtEndTests {
    /// One served model: its prompt policy, parser and forwarder route.
    struct Family: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let model: String
        let modelType: String
        /// The native channel's seed for a prompt whose thought is closed;
        /// nil keeps the raw-text route.
        let answerSeed: String?

        /// Qwen4-35B-A3B: native channels, calls withheld to the end.
        static let qwen4 = Family(testDescription: "Qwen4-35B-A3B", model: Qwen4ModelIdentity.qwen4MoERegistryModelID,
            modelType: "qwen4_moe", answerSeed: "<think></think>")
        /// Qwen 3.5: prompt-forced calls stream only with the schema guard off.
        static let qwen35 = Family(testDescription: "Qwen 3.5 9B", model: "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp",
            modelType: "qwen3_5", answerSeed: nil)
        /// MiMo V2.6: a native family whose unparsed frame fails the response.
        static let mimo = Family(testDescription: "MiMo V2.6", model: "fixture", modelType: "mimo_v2", answerSeed: "")
        /// Exact Flint: the same, with its own frames.
        static let flint = Family(testDescription: "Flint", model: "RecursiveSI/flint", modelType: "flint",
            answerSeed: "")
    }

    struct Served {
        var content = ""
        var reasoning = ""
        var calls: [String] = []
        var finish: String?
        var error: (any Error)?
    }

    static let tool = #"[{"type":"function","function":{"name":"weather","parameters":{"type":"object","#
        + #""properties":{"city":{"type":"string"}}}}}]"#
    static let qwenCall = "<tool_call>\n<function=weather>\n<parameter=city>\nParis\n</parameter>\n</function>\n</tool_call>"

    /// `output` one character per engine delta, then `finish`, served by the
    /// service as a Chat stream (`streams`) or a collected Chat response.
    /// `thinking`: the prompt opened the thought (Qwen4's `<think>` seed).
    static func serve(_ output: String, finish: String, family: Family = .qwen4, streams: Bool,
                      tools: Bool = true, choice: OpenAIToolChoice? = nil, thinking: Bool = false) async throws -> Served {
        let declared: [OpenAITool]? = try tools
            ? JSONDecoder().decode([OpenAITool].self, from: Data(Self.tool.utf8)) : nil
        // The coordinator path sets the Qwen think parser for every Qwen model
        // (`ProviderLoop.inferReasoningParser`).
        let request = OpenAIChatCompletionRequest(
            model: family.model, messages: [.init(role: .user, content: .text("Answer it."))],
            tools: declared, toolChoice: choice, reasoningParser: .qwen3, stream: streams, maxTokens: 64,
            streamOptions: .init(includeUsage: true))
        let service = MLXOpenAIService(engine: ScriptedTailEngine(output: output, finish: finish,
            modelType: family.modelType, nativePrefix: thinking ? "<think>" : family.answerSeed))
        return await TokenLimitCutPolicy.$cutFramesOverride.withValue(true) {
            if streams { return await Self.streamed(service, request) }
            return await Self.collected(service, request)
        }
    }

    /// A Chat stream's content, reasoning, call names and finish.
    static func streamed(_ service: MLXOpenAIService, _ request: OpenAIChatCompletionRequest) async -> Served {
        var served = Served()
        do {
            for try await frame in try await service.streamChatCompletionFrames(request: request) {
                guard let chunk = ProviderLoop.parseStreamChunk(frame) else { continue }
                served.content += chunk.contentDelta ?? ""
                served.reasoning += chunk.reasoningDelta ?? ""
                served.calls += (chunk.toolCallsDelta ?? []).compactMap { $0.function?.name }
                if let reason = chunk.finishReason { served.finish = reason }
            }
        } catch { served.error = error }
        return served
    }

    /// The same, from a collected Chat response.
    static func collected(_ service: MLXOpenAIService, _ request: OpenAIChatCompletionRequest) async -> Served {
        var served = Served()
        do {
            let response = try await service.createChatCompletion(request: request)
            guard let choice = response.choices.first else { return served }
            served.content = choice.message.content.text
            served.reasoning = choice.message.reasoningContent ?? ""
            served.calls = choice.message.toolCalls?.map(\.function.name) ?? []
            served.finish = choice.finishReason
        } catch { served.error = error }
        return served
    }

    static let finishes = ["length", "stop"]

    // MARK: - Held prefixes leave as text

    /// Qwen4-35B-A3B's answer ends in a held prefix of a marker its splitter or
    /// call parser watches (`<think>`, `</think>`, `<tool_call>`,
    /// `<function=`): the prefix is the answer's last text. At `length` the
    /// cut rule dropped it, so the content ended at the backtick before `<`.
    @Test(arguments: ["<", "</", "<t", "<tool_c", "<tool_call", "<thi", "</thi", "</think", "<func"], finishes)
    func aQwen4AnswerKeepsItsHeldTail(tail: String, finish: String) async throws {
        for streams in [true, false] {
            for tools in [true, false] {
                let served = try await Self.serve("Use a `" + tail, finish: finish, streams: streams, tools: tools)
                let label = "\(tail) \(finish) streams \(streams) tools \(tools)"
                #expect(served.error == nil, "\(label): \(String(describing: served.error))")
                #expect(served.content == "Use a `" + tail, "\(label)")
                #expect(served.reasoning.isEmpty && served.calls.isEmpty, "\(label)")
                #expect(served.finish == finish, "\(label)")
            }
        }
    }

    /// The same prefixes in an open thought are the thought's last text.
    @Test(arguments: ["<", "</", "</thi", "</think", "<thi", "<think"], finishes)
    func aQwen4ThoughtKeepsItsHeldTail(tail: String, finish: String) async throws {
        for streams in [true, false] {
            let served = try await Self.serve("Plan the fix " + tail, finish: finish, streams: streams, thinking: true)
            let label = "\(tail) \(finish) streams \(streams)"
            #expect(served.error == nil, "\(label): \(String(describing: served.error))")
            #expect(served.reasoning == "Plan the fix " + tail, "\(label)")
            #expect(served.content.isEmpty, "\(label)")
            #expect(served.finish == finish, "\(label)")
        }
    }

    /// After a closed thought, the answer's held tail leaves as content.
    @Test(arguments: finishes)
    func anAnswerAfterAThoughtKeepsItsHeldTail(finish: String) async throws {
        for streams in [true, false] {
            let served = try await Self.serve("Plan.</think>Use a `<tool_c", finish: finish, streams: streams,
                thinking: true)
            #expect(served.error == nil, "\(String(describing: served.error))")
            #expect(served.reasoning == "Plan." && served.content == "Use a `<tool_c", "streams \(streams)")
        }
    }

    /// Calls that stream (Qwen 3.5 to a client that streams) settle the end
    /// in `finishToolCalls`: the held tail is text there too.
    @Test(arguments: ["<", "<tool_c"], finishes)
    func aStreamedCallAnswerKeepsItsHeldTail(tail: String, finish: String) async throws {
        let served = try await Self.serve("Use a `" + tail, finish: finish, family: .qwen35, streams: true)
        #expect(served.error == nil, "\(String(describing: served.error))")
        #expect(served.content == "Use a `" + tail && served.calls.isEmpty)
        #expect(served.finish == finish)
    }

    /// A native family counts the held prefix the end flushes as a frame that
    /// did not parse; it opened none, so the answer is not refused (stop) and
    /// keeps it (`length`). `tool_choice: none` releases it as `auto` does.
    @Test(arguments: [Family.mimo, Family.flint], finishes)
    func aNativeFamilyAnswerKeepsItsHeldTail(family: Family, finish: String) async throws {
        for streams in [true, false] {
            for choice in [nil, OpenAIToolChoice.mode(.none)] where choice == nil || family.modelType == "mimo_v2" {
                for tail in ["<", "<tool_c"] {
                    let served = try await Self.serve("Checking. " + tail, finish: finish, family: family,
                        streams: streams, choice: choice)
                    let label = "\(tail) \(finish) streams \(streams) \(String(describing: choice))"
                    #expect(served.error == nil, "\(label): \(String(describing: served.error))")
                    #expect(served.content == "Checking. " + tail, "\(label)")
                    #expect(served.finish == finish, "\(label)")
                }
            }
        }
    }

    // MARK: - What stays as it was

    /// A whole start tag at the end opens a frame the cut left: never text,
    /// and the response ends `length`.
    @Test func aWholeStartTagAtTheCutIsStillAFrame() async throws {
        for streams in [true, false] {
            let served = try await Self.serve("Use a `<tool_call>", finish: "length", streams: streams)
            #expect(served.error == nil, "\(String(describing: served.error))")
            #expect(served.content == "Use a `" && served.calls.isEmpty, "streams \(streams): \(served.content)")
            #expect(served.finish == "length")
        }
    }

    /// A whole `</think>` at the end closes the thought and is not text. A
    /// whole `<think>` after answer text is that text, as a held prefix is
    /// (`ThinkMarkerInAnswerTests`); only one before any output opens a thought.
    @Test(arguments: finishes)
    func wholeThinkMarkersAtTheEndAreStillMarkers(finish: String) async throws {
        for streams in [true, false] {
            let closed = try await Self.serve("Plan.</think>", finish: finish, streams: streams, thinking: true)
            #expect(closed.error == nil && closed.reasoning == "Plan." && closed.content.isEmpty,
                "\(closed.reasoning) | \(closed.content)")
            let opened = try await Self.serve("Use a `<think>", finish: finish, streams: streams)
            #expect(opened.error == nil && opened.content == "Use a `<think>" && opened.reasoning.isEmpty,
                "\(opened.reasoning) | \(opened.content)")
        }
    }

    /// A call frame the cut left open after its start tag is never leaked as
    /// text, and the response ends `length`.
    @Test func anOpenedFrameTheCutLeftIsNotLeaked() async throws {
        for streams in [true, false] {
            let served = try await Self.serve("Answer.\n<tool_call>\n<function=weather>\n<parameter=city>\nPar",
                finish: "length", streams: streams)
            #expect(served.error == nil, "\(String(describing: served.error))")
            #expect(served.content == "Answer.\n" && served.calls.isEmpty, "streams \(streams): \(served.content)")
            #expect(served.finish == "length")
        }
    }

    /// After a call, a partial start tag the cut left is the next call's
    /// frame: still dropped (`TokenLimitCutPolicy`), withheld or streamed.
    @Test(arguments: [Family.qwen4, Family.qwen35])
    func aPartialStartTagAfterACallIsStillDroppedAtTheCut(family: Family) async throws {
        for streams in [true, false] {
            let served = try await Self.serve(Self.qwenCall + "\n<tool_c", finish: "length", family: family,
                streams: streams)
            #expect(served.error == nil, "\(String(describing: served.error))")
            #expect(served.calls == ["weather"], "streams \(streams)")
            #expect(!served.content.contains("<"), "streams \(streams): \(served.content)")
        }
    }

    /// A forced choice answers with calls only. Qwen4 withholds the call for
    /// both streaming and collected responses.
    @Test(arguments: finishes)
    func aForcedChoiceStillAnswersWithCallsOnly(finish: String) async throws {
        for streams in [true, false] {
            let withheld = try await Self.serve(Self.qwenCall + "\n<", finish: finish, streams: streams,
                choice: .mode(.required))
            #expect(withheld.error == nil, "\(String(describing: withheld.error))")
            #expect(withheld.calls == ["weather"] && withheld.content.isEmpty, "\(withheld.content)")
        }
    }

    /// The guard checks a prompt-forced call whole and drops the partial tag.
    /// On rollback the call has already streamed, so trailing text at a stop is refused.
    @Test(arguments: finishes, [true, false])
    func qwen35ForcedCallWithPartialTag(finish: String, guardEnabled: Bool) async throws {
        let result = try await ToolCallSchemaGuard.$enabled.withValue(guardEnabled) {
            try await Self.serve(Self.qwenCall + "\n<", finish: finish, family: .qwen35, streams: true,
                choice: .mode(.required))
        }
        #expect(result.calls == ["weather"])
        #expect(result.content.isEmpty)
        #expect(result.reasoning.isEmpty)
        if !guardEnabled && finish == "stop" {
            #expect(result.error.map { ProviderLoop.mapInferenceErrorToStatus($0) } == 422)
        } else {
            #expect(result.error == nil, "\(String(describing: result.error))")
        }
    }

    /// A native frame that opened and did not parse still fails the answer at
    /// a stop: only a lone partial start tag is exempt.
    @Test(arguments: [Family.mimo, Family.flint])
    func anOpenedNativeFrameStillFails(family: Family) async throws {
        let frame = family.modelType == "flint"
            ? "<tool_call>weather<arg_key>city</arg_key><arg_value>Par"
            : "<tool_call><function=weather><parameter=city>Par"
        for streams in [true, false] {
            let served = try await Self.serve("Checking. " + frame, finish: "stop", family: family, streams: streams)
            #expect(served.error != nil, "streams \(streams)")
            #expect(!served.content.contains("<tool_call>"), "streams \(streams): \(served.content)")
        }
    }

    // MARK: - The router's reading

    @Test func aPartialStartTagIsAProperPrefixOfAStartTag() {
        let router = NativeToolStreamRouter(handler: BatchedToolStreamHandler(format: .qwen35, tools: nil),
            requiresToolCall: false, nativePrefix: nil)
        for text in ["<", "<t", "<tool_c", "<tool_call"] { #expect(router.isPartialStartTag(text), "\(text)") }
        for text in ["", "<tool_call>", "</", "</thi", "<thi", "a<", "<tool_call>\n"] {
            #expect(!router.isPartialStartTag(text), "\(text)")
        }
        let bare = NativeToolStreamRouter(handler: nil, requiresToolCall: false, nativePrefix: nil)
        #expect(!bare.isPartialStartTag("<"))
    }

    /// At a cut on the complete-call path the residual keeps its partial start
    /// tag unless the response holds a call.
    @Test func theCompleteCallPathDropsAPartialStartTagOnlyAfterACall() throws {
        let request = OpenAIChatCompletionRequest(model: "m", messages: [.init(role: .user, content: .text("q"))],
            tools: try JSONDecoder().decode([OpenAITool].self, from: Data(Self.tool.utf8)))
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5")
        TokenLimitCutPolicy.$cutFramesOverride.withValue(true) {
            var router = NativeToolStreamRouter(handler: BatchedToolStreamHandler(format: .qwen35, tools: nil),
                requiresToolCall: false, nativePrefix: nil)
            #expect(router.settleCompleteCallsAtCut(residual: "<tool_c", droppedCalls: 0, calls: 0, prepared: prepared)
                == "<tool_c")
            #expect(router.settleCompleteCallsAtCut(residual: "Done. <", droppedCalls: 0, calls: 0, prepared: prepared)
                == "Done. <")
            #expect(!router.truncatedToolCall)
            #expect(router.settleCompleteCallsAtCut(residual: "Done. <tool_", droppedCalls: 0, calls: 1,
                prepared: prepared) == "Done. ")
            // A call the withheld check dropped at the cut is a call too.
            #expect(router.settleCompleteCallsAtCut(residual: "<", droppedCalls: 1, calls: 0, prepared: prepared) == "")
            #expect(router.truncatedToolCall)
        }
    }
}

/// The production prompt policy, parser resolution and forwarder for one
/// model over a scripted engine row: `output` one character per delta, then
/// the engine's finish. Splitter options are the scheduler's for the model.
private struct ScriptedTailEngine: MLXServerEngine {
    let output: String
    let finish: String
    let modelType: String
    let nativePrefix: String?

    func availableModels() async throws -> [MLXServerModel] { [] }

    func streamChatCompletion(
        request: OpenAIChatCompletionRequest
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.cutAnswersEndAtLength = true
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: modelType, streamToolCalls: true)
        let context = ChatTemplateFixContext(modelId: request.model, modelType: modelType)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for character in output { upstream.continuation.yield(.chunk(String(character))) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: output.count, tokensPerSecond: 0,
            finishReason: finish))
        upstream.continuation.finish()
        return try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model),
            toolHandler: handler, nativeReasoningPrefix: nativePrefix,
            preserveInnerReasoningSpans: ToolChoiceEnforcementPolicy.preservesInnerReasoningSpans(context),
            absorbStrayThinkClose: ToolChoiceEnforcementPolicy.absorbsStrayThinkClose(context),
            nativeMiMoChannels: modelType == "mimo_v2")
    }

    func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
    func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
    func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }
}
#endif
