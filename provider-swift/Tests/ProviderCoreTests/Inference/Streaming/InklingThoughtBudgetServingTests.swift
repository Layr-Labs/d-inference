// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Inkling 2's specials as single tokens (`Inkling2LoopGuardTests.SpecialTokenizer`),
/// with a prompt: the user's turn.
private final class InklingPromptTestTokenizer: MLXLMCommon.Tokenizer, @unchecked Sendable {
    private let specials = Inkling2LoopGuardTests.SpecialTokenizer()

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        specials.encode(text: text, addSpecialTokens: addSpecialTokens)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        specials.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { specials.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { specials.convertIdToToken(id) }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        encode(text: "<|message_user|>hi<|end_message|>", addSpecialTokens: false)
    }
}

/// The first row opens a thought and thinks, one character per delta; a row
/// nobody stops ends `.length` after a short wait. Any later submission is the
/// continuation: it answers "Answer: B" and stops.
private final class InklingThoughtCBv2Engine: CBv2Engine, @unchecked Sendable {
    static let thought = "The user says hi. Greet them back briefly, then offer to help with anything."

    private let lock = NSLock()
    private let tokenizer = InklingPromptTestTokenizer()
    private var continuations: [AsyncStream<CBv2Event>.Continuation] = []
    private var submitted: [CBv2Request] = []
    private var produced: [[Int]] = []
    private var cancels = 0

    var requests: [CBv2Request] { lock.withLock { submitted } }
    var outputs: [[Int]] { lock.withLock { produced } }
    var cancelCount: Int { lock.withLock { cancels } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        let index = lock.withLock {
            submitted.append(request)
            continuations.append(continuation)
            produced.append([])
            return submitted.count - 1
        }
        func emit(_ text: String) {
            let tokens = tokenizer.encode(text: text, addSpecialTokens: false)
            lock.withLock { produced[index] += tokens }
            continuation.yield(.delta(text: text, tokens: tokens, logprobs: nil))
        }
        if index == 0 {
            ["<|message_model|>", "<|content_thinking|>"].forEach(emit)
            for character in Self.thought { emit(String(character)) }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                self?.finish(index, .length)
            }
        } else {
            for character in "Answer: B" { emit(String(character)) }
            finish(index, .stop)
        }
        return stream
    }

    private func finish(_ index: Int, _ reason: CBv2FinishReason) {
        let (continuation, prompt, completion) = lock.withLock {
            defer { continuations[index] = AsyncStream<CBv2Event>.makeStream().continuation }
            return (continuations[index], submitted[index].promptTokens.count, produced[index].count)
        }
        continuation.yield(.finished(
            reason: reason, usage: CBv2Usage(promptTokens: prompt, completionTokens: completion)))
        continuation.finish()
    }

    func cancel(_ id: CBv2RequestID) {
        let index = lock.withLock {
            cancels += 1
            return submitted.lastIndex { $0.id == id }
        }
        if let index { finish(index, .cancelled) }
    }

    func capacity() -> CBv2CapacitySnapshot {
        .init(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0, kvBytesCapacity: 0, activeTokens: 0)
    }

    func shutdown() async {}
}

/// #2806's wiring: on the scheduler's text path, an Inkling 2 request on a Mac
/// whose only setting is the thought budget (`InklingThoughtBudget.current`;
/// the loop exit's own list leaves Inkling out) gets the thought exit the
/// budget builds, its thought stops at the budget, and the continuation answers.
@Suite("Inkling 2 thought budget (scheduler text path)")
struct InklingThoughtBudgetServingTests {
    static let modelID = "thinkingmachines/Inkling-2-Mini"
    static let modelType = "inkling2_loop"
    /// `<|end_message|><|message_model|><|content_text|>`: the thought's end and an open answer.
    static let exitTokens = [200_010, 200_001, 200_004]

    private final class TelemetrySink: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [TelemetryEvent] = []
        func add(_ event: TelemetryEvent) { lock.withLock { received.append(event) } }
        /// The thought budget's stops: "budget ends_thought" each.
        var budgetStops: [String] {
            lock.withLock {
                received.filter { $0.fields?["operation"]?.description == "engine_v2_thought_budget" }.map {
                    let budget = $0.fields?["thought_budget_tokens"]?.description ?? "-"
                    return "\(budget) \($0.fields?["ends_thought"]?.description ?? "-")"
                }
            }
        }
        var loopStops: Int {
            lock.withLock { received.filter { $0.fields?["operation"]?.description == "engine_v2_loop_guard" }.count }
        }
    }

    @Test("with only the budget set, the thought stops at the budget and the continuation answers")
    func theBudgetEndsTheThoughtAndTheContinuationAnswers() async throws {
        // A clean process's loop exit leaves Inkling out: only the budget can build its exit.
        let cleanProcess = GenerationLoopExitThinkingPolicy.setting(environment: [:])
        #expect(!GenerationLoopExitThinkingPolicy.defaultModelTypes.contains(Self.modelType))
        let tokenizer = TokenizerHandle(InklingPromptTestTokenizer())
        let engine = InklingThoughtCBv2Engine()
        let telemetry = TelemetrySink()
        let bridge = EngineV2Bridge(engine: engine, modelId: Self.modelID, tokenizer: tokenizer,
            eosTokenIds: [200_006], defaultMaxTokens: 64,
            maxConcurrentRequests: 1, emitTelemetry: { telemetry.add($0) })
        var scheduler = MultiModelBatchSchedulerEngine(registryProvider: {
            [Self.modelID: .init(tokenizer: tokenizer, modelType: Self.modelType, engineV2Bridge: bridge)]
        }, engineV2Usage: nil)
        scheduler.exitThinkingSetting = cleanProcess
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data("""
            {"model":"\(Self.modelID)","messages":[{"role":"user","content":"hi"}],"max_tokens":512}
            """.utf8))

        var content = ""
        var reasoning = ""
        var info: ServerGenerationInfo?
        try await InklingThoughtBudget.$current.withValue(16) {
            for try await event in try await scheduler.streamChatCompletion(request: request) {
                switch event {
                case .content(let text): content += text
                case .parsed(let parsed):
                    content += parsed.content
                    reasoning += parsed.reasoningContent ?? ""
                case .info(let value): info = value
                case .toolCall, .toolCallDelta, .logprobs: break
                }
            }
        }
        await bridge.shutdown()

        // The budget stopped the row once, inside its thought; no loop did.
        #expect(engine.cancelCount == 1)
        #expect(telemetry.budgetStops == ["16 true"])
        #expect(telemetry.loopStops == 0)
        // The continuation: the same prompt, every token the row produced, then the exit.
        let requests = engine.requests
        #expect(requests.count == 2)
        let first = try #require(requests.first)
        let continuation = try #require(requests.last)
        let firstOutput = try #require(engine.outputs.first)
        #expect(continuation.promptTokens == first.promptTokens + firstOutput + Self.exitTokens)
        #expect(continuation.maxTokens == min(first.maxTokens - firstOutput.count - Self.exitTokens.count,
            GenerationLoopExitThinkingPolicy.answerTokenLimit))
        // The client gets the thought as reasoning and the continuation as the answer.
        #expect(reasoning.hasPrefix(String(InklingThoughtCBv2Engine.thought.prefix(15))))
        #expect(!reasoning.contains("Answer"))
        #expect(content == "Answer: B")
        #expect(info?.stopReason == "stop")
        #expect(info?.promptTokens == first.promptTokens.count)
        #expect(info?.completionTokens == firstOutput.count + Self.exitTokens.count + 9)
    }
}
