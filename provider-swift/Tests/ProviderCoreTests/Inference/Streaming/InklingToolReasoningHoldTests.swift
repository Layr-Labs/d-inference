// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// An Inkling 2 `auto` tool request holds its visible thought until its first
/// call or answer byte, bounded by the first-content deadline
/// (`InklingToolReasoningHold`), so the call check can still refuse.
@Suite("Inkling auto tool request: visible thought held until the first call or answer")
struct InklingToolReasoningHoldTests {
    static let inkling = Inkling2ModelIdentity.modelType
    static let tools = #","tools":[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"location":{"type":"string"}},"required":["location"]}}}]"#

    static func prepared(_ extra: String = tools, checked: Bool = true) throws -> ToolChoicePromptPolicy.Prepared {
        let json = #"{"model":"m","messages":[{"role":"user","content":"Weather in Paris?"}]"# + extra + "}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: inkling)
        prepared.validatesAutoCallsBeforeStart = checked
        return prepared
    }

    static func thought(_ text: String) -> MLXServerGenerationEvent {
        .parsed(.init(content: "", reasoningContent: text))
    }

    static func applies(_ prepared: ToolChoicePromptPolicy.Prepared, channels: Bool = true, coordinator: Bool = true,
                        withholds: Bool = false, logprobs: Bool = false, enabled: Bool = true) -> Bool {
        InklingToolReasoningHold.applies(
            prepared: prepared, nativeInklingChannels: channels, servesCoordinator: coordinator,
            withholdsReasoning: withholds, logprobs: logprobs, enabled: enabled)
    }

    @Test func theSwitchIsOnUnlessSetOff() {
        #expect(InklingToolReasoningHold.environmentKey == "DARKBLOOM_INKLING_TOOL_REASONING_HOLD")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(InklingToolReasoningHold.environmentKey))
        #expect(InklingToolHeartbeatHold.isEnabled(nil))
        for raw in ["0", " OFF ", "false", "No"] { #expect(!InklingToolHeartbeatHold.isEnabled(raw), "\(raw)") }
    }

    @Test func onlyACheckedAutoRequestShowingItsThoughtHolds() throws {
        let auto = try Self.prepared()
        #expect(Self.applies(auto))
        #expect(!Self.applies(auto, enabled: false))
        #expect(!Self.applies(auto, channels: false), "not Inkling 2")
        #expect(!Self.applies(auto, coordinator: false), "a local request has no other Mac")
        #expect(!Self.applies(auto, withholds: true), "a withheld thought has its heartbeat hold")
        #expect(!Self.applies(auto, logprobs: true))
        #expect(!Self.applies(try Self.prepared(checked: false)), "calls returned as generated anyway")
        #expect(!Self.applies(try Self.prepared(Self.tools + #","tool_choice":"required""#)))
        #expect(!Self.applies(try Self.prepared(Self.tools + #","tool_choice":"none""#)))
        #expect(!Self.applies(try Self.prepared("")), "no tools")
    }

    @Test func theHoldEndsBeforeTheDeadlineOrAfterTheFallback() {
        let start = ContinuousClock.now
        #expect(InklingToolReasoningHold.releaseAt(start: start, deadline: nil) == start + .seconds(8))
        let far = FirstContentDeadline(relativeBudgetMilliseconds: 60_000, receivedAt: start)
        #expect(InklingToolReasoningHold.releaseAt(start: start, deadline: far) == start + .seconds(8))
        let near = FirstContentDeadline(relativeBudgetMilliseconds: 10_000, receivedAt: start)
        #expect(InklingToolReasoningHold.releaseAt(start: start, deadline: near) == start + .seconds(6))
    }

    @Test func aGateThatHoldsNothingPassesEverything() {
        var gate = InklingToolReasoningHold.Gate(releaseAt: nil)
        #expect(!gate.holding)
        #expect(!gate.holds(Self.thought("a")))
        #expect(gate.release().isEmpty)
        #expect(gate.expire(now: .now + .seconds(60)).isEmpty)
    }

    @Test func theThoughtLeavesInOrderWithTheFirstOtherEvent() {
        let start = ContinuousClock.now
        var gate = InklingToolReasoningHold.Gate(releaseAt: start + .seconds(8))
        #expect(gate.holds(Self.thought("Let me ")))
        #expect(gate.holds(Self.thought("check.")))
        // Only reasoning alone is held: the heartbeat's empty thought, answer
        // text and calls are not.
        #expect(!gate.holds(InklingWithheldReasoningHeartbeat.event))
        #expect(!gate.holds(.content("Sunny.")))
        #expect(gate.holding)
        #expect(gate.expire(now: start + .seconds(7)).isEmpty, "before its time")
        #expect(gate.release() == [Self.thought("Let me check.")])
        #expect(!gate.holding)
        // After the hold, a thought streams as before.
        #expect(!gate.holds(Self.thought("More.")))
        #expect(gate.release().isEmpty)
    }

    @Test func theHoldsTimeEndsIt() {
        let start = ContinuousClock.now
        var gate = InklingToolReasoningHold.Gate(releaseAt: start + .seconds(8))
        #expect(gate.holds(Self.thought("Thinking")))
        #expect(gate.expire(now: start + .seconds(8)) == [Self.thought("Thinking")])
        #expect(!gate.holding)
        #expect(!gate.holds(Self.thought(" on")))
        #expect(gate.expire(now: start + .seconds(9)).isEmpty)
    }

    /// The engine's send, in miniature: a held thought does not start the
    /// response, so the checked call that breaks the declaration is refused
    /// with nothing sent; once the thought has left, it leaves as generated.
    @Test func aHeldThoughtKeepsABreakingCallRefusable() throws {
        let prepared = try Self.prepared()
        let offSchema = ToolCall(function: .init(name: "get_weather", arguments: ["location": .int(3)]))
        let undeclared = ToolCall(function: .init(name: "get_time", arguments: ["zone": .string("CET")]))

        var gate = InklingToolReasoningHold.Gate(releaseAt: .now + .seconds(8))
        var sent: [MLXServerGenerationEvent] = []
        var started = false
        func send(_ event: MLXServerGenerationEvent) {
            if gate.holds(event) { return }
            for held in gate.release() + [event] {
                sent.append(held)
                started = true
            }
        }
        send(Self.thought("The user wants the weather."))
        #expect(sent.isEmpty)
        #expect(!started)
        for bad in [offSchema, undeclared] {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([bad], prepared: prepared, responseStarted: started)
            }
        }

        // Unheld (the switch off, or the hold's time ran out): the thought
        // started the response, and the call leaves as generated, as in 0.10.20.
        var unheld = InklingToolReasoningHold.Gate(releaseAt: nil)
        #expect(!unheld.holds(Self.thought("The user wants the weather.")))
        try ToolConstraintValidation.validate([offSchema], prepared: prepared, responseStarted: true)
    }
}
