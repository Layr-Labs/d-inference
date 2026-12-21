// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// With `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD` on (the default), a
/// Gemma 4 `auto` tool request holds its thought, which reaches the stream as
/// answer text, until the first byte past it (`InklingToolReasoningHold`,
/// `Mode.gemmaThoughtText`), so `GemmaAutoCallCheck` can still refuse a call
/// that follows it and `GemmaAutoCallRetry` serve it once more.
@Suite("Gemma auto tool request: thought held until the first byte past it")
struct GemmaToolReasoningHoldTests {
    typealias Hold = InklingToolReasoningHold

    static func gate() -> Hold.Gate { Hold.Gate(releaseAt: .now + .seconds(8), mode: .gemmaThoughtText) }

    static func applies(_ prepared: ToolChoicePromptPolicy.Prepared, gemma: Bool = true, coordinator: Bool = true,
                        logprobs: Bool = false, enabled: Bool = true) -> Bool {
        Hold.appliesToGemma(prepared: prepared, gemmaThoughtText: gemma, servesCoordinator: coordinator,
            logprobs: logprobs, enabled: enabled)
    }

    @Test func theSwitchIsOnUnlessSetOffAndReachesTheLaunchdJob() {
        #expect(Hold.gemmaEnvironmentKey == "DARKBLOOM_GEMMA_TOOL_REASONING_HOLD")
        for (raw, on) in [(nil, true), ("", true), ("0", false), ("off", false), ("no", false), (" False ", false),
                          ("1", true), (" On ", true), ("true", true), ("YES", true)] as [(String?, Bool)] {
            #expect(InklingToolHeartbeatHold.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[Hold.gemmaEnvironmentKey] == nil { #expect(Hold.gemmaEnabled) }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Hold.gemmaEnvironmentKey))
        #expect(LaunchAgent.passthroughEnvironment(from: [Hold.gemmaEnvironmentKey: "1"])[Hold.gemmaEnvironmentKey]
            == "1")
        for modelType in ["gemma4", "gemma4_text"] {
            #expect(Hold.writesGemmaThoughtText(modelType: modelType), "\(modelType)")
        }
        for other in ["diffusion_gemma", "qwen3_5", Inkling2ModelIdentity.modelType] {
            #expect(!Hold.writesGemmaThoughtText(modelType: other), "\(other)")
        }
        #expect(!Hold.writesGemmaThoughtText(modelType: nil))
    }

    @Test func onlyACheckedGemmaAutoRequestWithToolsOnTheCoordinatorPathHolds() throws {
        let auto = try GemmaAutoCallCheckTests.prepared(GemmaAutoCallCheckTests.request(), checked: true)
        #expect(Self.applies(auto))
        #expect(!Self.applies(auto, enabled: false))
        #expect(!Self.applies(auto, gemma: false), "not Gemma 4")
        #expect(!Self.applies(auto, coordinator: false), "a local request has no other Mac")
        #expect(!Self.applies(auto, logprobs: true))
        #expect(!Self.applies(try GemmaAutoCallCheckTests.prepared(GemmaAutoCallCheckTests.request(), checked: false)),
                "calls returned as generated anyway")
        #expect(!Self.applies(try GemmaAutoCallCheckTests.prepared(
            GemmaAutoCallCheckTests.request(choice: "required"), checked: true)))
        let json = #"{"model":"gemma-4-26b-qat-4bit","messages":[{"role":"user","content":"hi"}]}"#
        var toolless = try ToolChoicePromptPolicy.prepare(
            JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8)), modelType: "gemma4")
        toolless.validatesAutoCallsBeforeStart = true
        #expect(!Self.applies(toolless), "no tools")
        // The mode is the request's: an Inkling 2 request never holds text.
        #expect(!Hold.Gate(releaseAt: .now + .seconds(8)).takesText)
    }

    @Test func aThoughtSplitAcrossPiecesLeavesInOnePieceBeforeTheAnswer() {
        var gate = Self.gate()
        let pieces = ["<|cha", "nnel>thought\nThe user", " wants it.<chan", "nel|>", "\n"]
        var left: [MLXServerGenerationEvent] = []
        for piece in pieces { left += gate.pass(text: piece) }
        #expect(left.isEmpty)
        #expect(gate.holding)
        let answer = gate.pass(text: "Sunny.")
        #expect(answer == [.content("<|channel>thought\nThe user wants it.<channel|>\n"), .content("Sunny.")])
        #expect(!gate.holding && !gate.takesText)
        let after = gate.release()
        #expect(after.isEmpty)
    }

    @Test func aPieceThatClosesTheThoughtAndStartsTheAnswerIsSplit() {
        var gate = Self.gate()
        let left = gate.pass(text: "<|channel>thought\nok<channel|>Sunny")
        #expect(left == [.content("<|channel>thought\nok<channel|>"), .content("Sunny")])
        #expect(!gate.holding)
    }

    @Test func textThatOpensNoThoughtLeavesAtOnce() {
        var plain = Self.gate()
        let answer = plain.pass(text: "Sunny.")
        #expect(answer == [.content("Sunny.")])
        #expect(!plain.holding)

        // Only the bytes that can still be the marker wait.
        var lookalike = Self.gate()
        let waiting = lookalike.pass(text: "\n<|cha")
        #expect(waiting.isEmpty)
        let notMarker = lookalike.pass(text: "t> hi")
        #expect(notMarker == [.content("\n<|chat> hi")])
        #expect(!lookalike.holding)
    }

    @Test func theHoldsTimeOrTheFirstOtherEventReleasesTheThought() {
        let start = ContinuousClock.now
        var gate = Hold.Gate(releaseAt: start + .seconds(8), mode: .gemmaThoughtText)
        let held = gate.pass(text: "<|channel>thought\nThinking")
        #expect(held.isEmpty)
        let early = gate.expire(now: start + .seconds(7))
        #expect(early.isEmpty, "before its time")
        let expired = gate.expire(now: start + .seconds(8))
        #expect(expired == [.content("<|channel>thought\nThinking")])
        #expect(!gate.holding)

        // A Gemma gate holds no reasoning event; the engine's send releases
        // the held text before any event the gate does not take.
        var other = Self.gate()
        let piece = other.pass(text: "<|channel>thought\nx")
        #expect(piece.isEmpty)
        let holdsReasoning = other.holds(.parsed(.init(content: "", reasoningContent: "y")))
        #expect(!holdsReasoning)
        let released = other.release()
        #expect(released == [.content("<|channel>thought\nx")])
    }

    /// The forwarder over a scripted Gemma 4 output on the coordinator path
    /// (or not): what the client receives, in order, and the error that ended it.
    static func serve(_ text: [String], coordinator: Bool, enabled: Bool = Hold.gemmaEnabled) async throws
        -> (events: [String], error: (any Error)?)
    {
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
        let stream = try await InklingWithheldReasoningHeartbeat.$enabled.withValue(coordinator) {
            try engine._testMakeEventStream(
                upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
                releaseBox: OneShotRelease(release: { _ in }, modelId: request.model), toolHandler: handler,
                gemmaThoughtText: true, gemmaHoldEnabled: enabled)
        }
        var events: [String] = []
        do {
            for try await event in stream {
                switch event {
                case .content(let text): events.append("content:" + text)
                case .toolCall(let call): events.append("call:" + call.function.name)
                case .toolCallDelta(let delta):
                    if let call = delta.completed { events.append("call:" + call.function.name) }
                default: break
                }
            }
        } catch {
            return (events, error)
        }
        return (events, nil)
    }

    @Test func aHeldThoughtKeepsABreakingCallRefusableWithNothingSent() async throws {
        let thought = ["<|channel>thought\nThe user wants", " the weather.<channel|>"]
        let missing = "<|tool_call>call:get_weather{days:3}<tool_call|>"
        let valid = #"<|tool_call>call:get_weather{location:<|"|>Paris<|"|>,days:3}<tool_call|>"#

        let refused = try await Self.serve(thought + [missing], coordinator: true)
        #expect(refused.events.isEmpty)
        guard case .toolChoiceViolation? = refused.error as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected a tool_choice violation, got \(String(describing: refused.error))"); return
        }

        // A valid call leaves after the thought, which leaves in one piece.
        let served = try await Self.serve(thought + [valid], coordinator: true)
        #expect(served.error == nil)
        #expect(served.events.last == "call:get_weather")
        let before = served.events.dropLast()
        #expect(before.count <= 1)
        #expect(before.allSatisfy { $0.hasPrefix("content:") && $0.contains("The user wants the weather.") })

        // Without the hold, the thought starts the response. Only rollback
        // lets the call missing its required location leave after that point.
        for (coordinator, enabled) in [(false, true), (true, false)] {
            for guarded in [true, false] {
                let unheld = try await ToolCallSchemaGuard.$enabled.withValue(guarded) {
                    try await Self.serve(thought + [missing], coordinator: coordinator, enabled: enabled)
                }
                #expect(unheld.error == nil)
                if guarded {
                    #expect(unheld.events.allSatisfy { $0.hasPrefix("content:") })
                    #expect(unheld.events.map { $0.dropFirst("content:".count) }.joined() == thought.joined())
                } else {
                    #expect(unheld.events.last == "call:get_weather")
                }
            }
        }
    }

    /// A held Gemma 4 thought leaves at most 5 s after the stream starts, with
    /// or without a first-content deadline (4 s before it when that is
    /// sooner), so a refusal at its end and the same-Mac retry still fit
    /// OpenRouter's no-byte cut; Inkling 2 and Qwen4 keep `fallbackHold`.
    @Test func aGemmaThoughtIsHeldAtMostFiveSeconds() {
        #expect(Hold.gemmaFallbackHold == .seconds(5))
        #expect(Hold.gemmaFallbackHold < Hold.fallbackHold)
        #expect(Hold.fallback(for: .gemmaThoughtText) == .seconds(5))
        #expect(Hold.fallback(for: .inklingReasoning) == Hold.fallbackHold)
        let start = ContinuousClock.now
        #expect(Hold.releaseAt(start: start, deadline: nil, fallback: Hold.gemmaFallbackHold) == start + .seconds(5))
        #expect(Hold.releaseAt(start: start, deadline: nil) == start + Hold.fallbackHold)
    }

    /// A thinking-first call that breaks a schema Gemma's grammar can hold:
    /// the thought is held, the call refused with nothing sent, and the
    /// refusal is one the same-Mac retry serves, whose response is the
    /// retry's alone (`GemmaAutoCallRetry`).
    @Test func aThinkingFirstBreakingCallIsHeldRefusedAndRetriedOnTheSameMac() async throws {
        let thought = ["<|channel>thought\nThe user wants", " the weather.<channel|>"]
        let typeMiss = #"<|tool_call>call:get_weather{location:<|"|>Paris<|"|>,days:<|"|>three<|"|>}<tool_call|>"#
        let refused = try await Self.serve(thought + [typeMiss], coordinator: true)
        #expect(refused.events.isEmpty, "nothing left: not the thought, not the call")
        let error = try #require(refused.error)
        guard case .toolChoiceViolation? = error as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected a tool_choice violation, got \(error)"); return
        }
        #expect(InklingAutoCallRetry.isRetryable(error))
        let request = try GemmaAutoCallCheckTests.request()
        let prepared = try GemmaAutoCallCheckTests.prepared(request, checked: true)
        #expect(GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: "gemma4",
            logprobs: false, enabled: true, checked: true))
        let retried = MLXServerGenerationEvent.content("framed call")
        let spliced = InklingAutoCallRetry.splice(
            first: GemmaAutoCallRetryTests.events([], failing: error),
            retryable: InklingAutoCallRetry.isRetryable) { GemmaAutoCallRetryTests.events([retried]) }
        var received: [MLXServerGenerationEvent] = []
        for try await event in spliced { received.append(event) }
        #expect(received == [retried])
    }
}
