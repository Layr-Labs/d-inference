// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B's think marker in its answer, through client stop strings:
/// the native channel splitter keeps a `<think>` the answer writes as answer
/// text (`ThinkMarkerInAnswerTests`), and the scheduler now gives the row's
/// stop matcher the same rule (`ReasoningStopScope.leadingThink`). Before, the
/// matcher read the tag as the start of a thought: a stop after it never
/// matched, so the answer ran on to its limit. Served through the scheduler,
/// a scripted engine row that runs the engine's matcher (`StopHoldback`) on
/// the request's stops and scope, and the service, streamed and collected.
@Suite("A stop after a `<think>` the answer writes ends the answer")
struct ThinkTagStopScopeTests {
    static let model = Qwen4ModelIdentity.qwen4MoERegistryModelID

    struct Served {
        var content = ""
        var reasoning = ""
        var finish: String?
        var error: (any Error)?
        /// The stop scope the scheduler submitted with the row.
        var scope: CBv2StopStringScope?
    }

    /// `output` one engine step per piece, for Qwen4 with thinking off (the
    /// prompt closes an empty thought) or on (`thinking`: the prompt opens it),
    /// with the client stop `END`.
    static func serve(_ output: [String], thinking: Bool = false, streams: Bool) async throws -> Served {
        let engine = StopMatchingCBv2Engine(output: output)
        let tokenizer = TokenizerHandle(FixedThinkingTokenizer(thinking: thinking))
        let bridge = EngineV2Bridge(engine: engine, modelId: Self.model, tokenizer: tokenizer,
            eosTokenIds: [248_046, 248_044], defaultMaxTokens: 64)
        let scheduler = MultiModelBatchSchedulerEngine(registryProvider: {
            [Self.model: .init(tokenizer: tokenizer, modelType: "qwen4_moe", engineV2Bridge: bridge)]
        })
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data("""
        {"model":"\(Self.model)","messages":[{"role":"user","content":"hi"}],"reasoning_parser":"qwen3",\
        "max_tokens":64,"stop":["END"],"stream":\(streams)}
        """.utf8))
        let service = MLXOpenAIService(engine: scheduler)
        var served = Served()
        do {
            if streams {
                for try await frame in try await service.streamChatCompletionFrames(request: request) {
                    guard let chunk = ProviderLoop.parseStreamChunk(frame) else { continue }
                    served.content += chunk.contentDelta ?? ""
                    served.reasoning += chunk.reasoningDelta ?? ""
                    if let reason = chunk.finishReason { served.finish = reason }
                }
            } else {
                let response = try await service.createChatCompletion(request: request)
                let choice = try #require(response.choices.first)
                served.content = choice.message.content.text
                served.reasoning = choice.message.reasoningContent ?? ""
                served.finish = choice.finishReason
            }
        } catch { served.error = error }
        await bridge.shutdown()
        served.scope = engine.requests.first?.stopStringScope
        return served
    }

    /// The answer writes the tag, whole or as the model may sample it, and a
    /// close after it: the stop ends the answer there.
    static let answers: [[String]] = [
        ["Use", " `", "<think>", "`", " to", " open.", "END", " more"],
        ["Use", " `", "<", "th", "ink>", "`", " to", " open.", "END", " more"],
        ["Use", " `<", "think>", "`", " to", " open.", "END", " more"],
        ["Use", " `", "<think>", "`", " then", " `", "</think>", "`.", "END", " more"],
    ]

    @Test(arguments: answers, [true, false])
    func aStopAfterTheAnswersTagEndsTheAnswer(output: [String], streams: Bool) async throws {
        let served = try await Self.serve(output, streams: streams)
        let label = "\(output) streams \(streams)"
        let answer = output.prefix { $0 != "END" }.joined()
        #expect(served.error == nil, "\(label): \(String(describing: served.error))")
        #expect(served.content == answer, "\(label): \(served.content.debugDescription)")
        #expect(served.reasoning.isEmpty, "\(label): \(served.reasoning.debugDescription)")
        #expect(served.finish == "stop", "\(label)")
        #expect(served.scope == CBv2StopStringScope(excluding: [ReasoningStopScope.leadingThink]), "\(label)")
    }

    /// A thought the output opens before its answer, after framing whitespace
    /// or none, is still a thought: a stop in it does not match, and one in the
    /// answer after it does.
    @Test(arguments: ["", "\n\n"], [true, false])
    func aStopInsideAThoughtStillDoesNotMatch(lead: String, streams: Bool) async throws {
        let output = (lead.isEmpty ? [] : [lead]) + ["<think>", "Plan", " END", ".", "</think>", "Answer.", "END", " more"]
        let served = try await Self.serve(output, streams: streams)
        let label = "\(lead.debugDescription) streams \(streams)"
        #expect(served.error == nil, "\(label): \(String(describing: served.error))")
        #expect(served.reasoning == "Plan END.", "\(label): \(served.reasoning.debugDescription)")
        #expect(served.content.trimmingCharacters(in: .whitespacesAndNewlines) == "Answer.",
                "\(label): \(served.content.debugDescription)")
        #expect(served.finish == "stop", "\(label)")
    }

    /// A thinking prompt's thought keeps the scope it had: the prompt opened
    /// the thought, after which a `<think>` reopens one for every reader.
    @Test(arguments: [true, false])
    func aThinkingPromptKeepsItsScope(streams: Bool) async throws {
        let output = ["Plan", " END", ".", "</think>", "Answer", " ", "<think>", "More END", "</think>", ".", "END", " x"]
        let served = try await Self.serve(output, thinking: true, streams: streams)
        #expect(served.error == nil, "streams \(streams): \(String(describing: served.error))")
        #expect(served.scope == CBv2StopStringScope(excluding: [ReasoningStopScope.think], startingInside: true))
        #expect(served.reasoning == "Plan END.More END", "streams \(streams): \(served.reasoning.debugDescription)")
        #expect(served.content == "Answer .", "streams \(streams): \(served.content.debugDescription)")
        #expect(served.finish == "stop")
    }
}

/// Nemotron Super on its owner's route (`NemotronSuperLocalBinding`): its
/// channel never opens a thought from the output (`NemotronSuperReasoningChannel`),
/// so with thinking off a `<think>` in the answer is answer text, and the stop
/// scope the owner submits (`ReasoningStopScope.nemotronSuper`) now lets a stop
/// after it match. The row's text, as the engine's matcher releases it, then
/// goes through Super's own output (`NemotronSuperLocalOutput`), streamed and
/// collected.
@Suite("A stop after a `<think>` in a Super answer ends the answer")
struct SuperThinkTagStopScopeTests {
    /// Super's markers at their real ids (`<|im_end|>` 11, `<think>` 12,
    /// `</think>` 13) in a byte-spelled vocabulary, as `NemotronSuperLoopGuardTests`.
    static let markers: [(String, Int)] = [("<think>", 12), ("</think>", 13), ("<|im_end|>", 11)]
    static func tokens(_ text: String) -> [Int] { GemmaThoughtTestTokenizer.tokens(text, markers: markers) }

    /// Super's generation prompt: the thought open (thinking on) or an empty closed one.
    static func prompt(thinking: Bool) -> [Int] {
        tokens("<|im_start|>user\nhi<|im_end|>\n<|im_start|>assistant\n" + (thinking ? "<think>\n" : "<think></think>"))
    }

    private actor Row {
        var chunks: [String] = []
        var stopReason: String?
        func record(_ event: GenerationEvent) {
            switch event {
            case .chunk(let text): chunks.append(text)
            case .info(_, _, _, let reason): stopReason = reason
            default: break
            }
        }
    }

    struct Served {
        var content = ""
        var reasoning = ""
        var finish: String?
        var scope: CBv2StopStringScope?
    }

    /// `output` one engine step per piece, with the client stop `END`.
    static func serve(_ output: [String], thinking: Bool, streams: Bool) async throws -> Served {
        let engine = StopMatchingCBv2Engine(output: output, tokens: { Self.tokens($0) })
        let tokenizer = TokenizerHandle(GemmaThoughtTestTokenizer(markers: Self.markers))
        let bridge = EngineV2Bridge(engine: engine, modelId: NemotronSuperLocalBinding.modelID, tokenizer: tokenizer,
            eosTokenIds: [11], defaultMaxTokens: 64, maxConcurrentRequests: 1)
        let binding = NemotronSuperLocalBinding(acquire: { model in
            .init(tokenizer: tokenizer, releaseToken: OneShotRelease(release: { _ in }, modelId: model),
                  engineV2Bridge: bridge)
        })
        let plan = try NemotronSuperRequestPlan(body: Data("""
        {"model":"\(NemotronSuperLocalBinding.modelID)","max_tokens":64,"stop":["END"],\
        "chat_template_kwargs":{"enable_thinking":\(thinking)},"messages":[{"role":"user","content":"hi"}]}
        """.utf8))
        let row = Row()
        try await SuperStopScope.$override.withValue(true) {
            try await binding.run(request: plan.bridgeRequest, promptTokens: Self.prompt(thinking: thinking),
                                  onEvent: { await row.record($0) })
        }
        await bridge.shutdown()
        var answer = try NemotronSuperLocalOutput(plan: plan, streaming: streams)
        var events: [MLXServerGenerationEvent] = []
        for chunk in await row.chunks { events += try answer.append(chunk) }
        let finished = try answer.finish()
        events += finished.events
        var served = Served(finish: await row.stopReason, scope: engine.requests.first?.stopStringScope)
        if streams {
            for case .parsed(let parsed) in events {
                served.content += parsed.content
                served.reasoning += parsed.reasoningContent ?? ""
            }
        } else {
            served.content = finished.result.content
            served.reasoning = finished.result.reasoning ?? ""
        }
        return served
    }

    static let answers: [[String]] = [
        ["Use", " `", "<think>", "`", " to", " open.", "END", " more"],
        ["Use", " `", "<", "th", "ink>", "`", " to", " open.", "END", " more"],
        ["Use", " `", "<think>", "`", " then", " `", "</think>", "`.", "END", " more"],
    ]

    /// Thinking off: before, the tag opened an excluded span and the answer
    /// ran on past the stop to its limit.
    @Test(arguments: answers, [true, false])
    func thinkingOffAStopAfterTheAnswersTagEndsTheAnswer(output: [String], streams: Bool) async throws {
        let served = try await Self.serve(output, thinking: false, streams: streams)
        let label = "\(output) streams \(streams)"
        #expect(served.content == output.prefix { $0 != "END" }.joined(), "\(label): \(served.content.debugDescription)")
        #expect(served.reasoning.isEmpty, "\(label): \(served.reasoning.debugDescription)")
        #expect(served.finish == "stop", "\(label)")
        #expect(served.scope == CBv2StopStringScope(excluding: [ReasoningStopScope.leadingThink]), "\(label)")
    }

    /// Thinking on keeps its scope: the prompt opened the thought, so the
    /// span has opened already; a stop in the thought does not match, and one
    /// in the answer after it does.
    @Test(arguments: [true, false])
    func thinkingOnKeepsItsScope(streams: Bool) async throws {
        let output = ["Plan", " END", ".", "</think>", "Answer.", "END", " more"]
        let served = try await Self.serve(output, thinking: true, streams: streams)
        #expect(served.scope == CBv2StopStringScope(excluding: [ReasoningStopScope.think], startingInside: true))
        #expect(served.reasoning == "Plan END.", "streams \(streams): \(served.reasoning.debugDescription)")
        #expect(served.content == "Answer.", "streams \(streams): \(served.content.debugDescription)")
        #expect(served.finish == "stop")
    }

    /// The loop exit's continuation starts after the `</think>` the exit wrote,
    /// in Super's answer: its span opens only before answer text too.
    @Test func theLoopExitsContinuationTakesTheRule() {
        let tokenizer = GemmaThoughtTestTokenizer(markers: Self.markers)
        let scopes = SuperStopScope.$override.withValue(true) {
            (ReasoningStopScope.nemotronSuper(promptTokens: Self.prompt(thinking: true) + Self.tokens("Plan.") + [13],
                                              declaresTools: false, tokenizer: tokenizer),
             ReasoningStopScope.nemotronSuper(promptTokens: Self.prompt(thinking: true),
                                              declaresTools: true, tokenizer: tokenizer))
        }
        #expect(scopes.0 == CBv2StopStringScope(excluding: [ReasoningStopScope.leadingThink]))
        #expect(scopes.1 == CBv2StopStringScope(
            excluding: [ReasoningStopScope.think, ReasoningStopScope.thinkToolCall], startingInside: true))
    }
}

/// `QwenByteTestTokenizer`, whose template renders the thinking-on prompt
/// (`<think>\n` left open) or the thinking-off one (an empty closed thought)
/// whatever the request's controls.
private struct FixedThinkingTokenizer: MLXLMCommon.Tokenizer {
    let thinking: Bool
    private let base = QwenByteTestTokenizer()

    init(thinking: Bool) { self.thinking = thinking }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        base.encode(text: text, addSpecialTokens: addSpecialTokens)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        base.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
    var bosToken: String? { nil }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { nil }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?) throws -> [Int] {
        QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: thinking))
    }
}

/// One row as the engine serves it: each piece of `output` is one step, its
/// text through the row's stop matcher (`StopHoldback` with the request's
/// stops and scope, as the engine's detokenizer runs it). A matched stop ends
/// the row `.stop`; otherwise the held tail is flushed and it ends `.length`.
private final class StopMatchingCBv2Engine: CBv2Engine, @unchecked Sendable {
    let output: [String]
    /// How the model's vocabulary spells a piece.
    let tokens: @Sendable (String) -> [Int]
    private let lock = NSLock()
    private var submitted: [CBv2Request] = []

    init(output: [String], tokens: @escaping @Sendable (String) -> [Int] = { QwenByteTestTokenizer.tokens($0) }) {
        self.output = output
        self.tokens = tokens
    }

    var requests: [CBv2Request] { lock.withLock { submitted } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        lock.withLock { submitted.append(request) }
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        let holdback = StopHoldback(stopStrings: request.stopStrings, scope: request.stopStringScope)
        var generated = 0
        var reason = CBv2FinishReason.length
        for piece in output {
            let ids = self.tokens(piece)
            generated += ids.count
            let scan = holdback.ingest(piece)
            continuation.yield(.delta(text: scan.text, tokens: ids, logprobs: nil))
            if scan.stopped {
                reason = .stop
                break
            }
        }
        if reason == .length {
            let tail = holdback.flush()
            if !tail.isEmpty { continuation.yield(.delta(text: tail, tokens: [], logprobs: nil)) }
        }
        continuation.yield(.finished(
            reason: reason, usage: CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: generated)))
        continuation.finish()
        return stream
    }

    func cancel(_ id: CBv2RequestID) {}

    func capacity() -> CBv2CapacitySnapshot {
        .init(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }

    func shutdown() async {}
}
