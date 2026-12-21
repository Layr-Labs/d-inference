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
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Inkling auto tool request: visible thought held until the first call or answer", .toolCallSchemaGuardOff)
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

    @Test func theSwitchIsOffUnlessSetOn() {
        #expect(InklingToolReasoningHold.environmentKey == "DARKBLOOM_INKLING_TOOL_REASONING_HOLD")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(InklingToolReasoningHold.environmentKey))
        // The switch reads InklingAutoCallRetry's on-words parse: off unless an on word.
        #expect(InklingToolReasoningHold.enabled
            == InklingAutoCallRetry.isEnabled(ProcessInfo.processInfo.environment[InklingToolReasoningHold.environmentKey]))
        #expect(!InklingAutoCallRetry.isEnabled(nil))
        for raw in ["1", " ON ", "true", "Yes"] { #expect(InklingAutoCallRetry.isEnabled(raw), "\(raw)") }
        for raw in ["0", "off", "false", "no", "2", ""] { #expect(!InklingAutoCallRetry.isEnabled(raw), "\(raw)") }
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

    /// The dev-channel lab seam: on only in a dev-channel build with the key set
    /// to exactly `1`; never in a prod or staging build.
    @Test func theLabSeamIsOnlyForDevChannelBuilds() {
        let key = InklingToolReasoningHold.labLocalEnvironmentKey
        #expect(key == "DARKBLOOM_LAB_REASONING_HOLD_LOCAL")
        #expect(InklingToolReasoningHold.labLocalApplies(environment: [key: "1"], channel: .dev))
        for raw in ["0", "true", "on", " 1", ""] {
            #expect(!InklingToolReasoningHold.labLocalApplies(environment: [key: raw], channel: .dev), "\(raw)")
        }
        #expect(!InklingToolReasoningHold.labLocalApplies(environment: [:], channel: .dev))
        for channel in BuildEnvironment.allCases where channel != .dev {
            #expect(!InklingToolReasoningHold.labLocalApplies(environment: [key: "1"], channel: channel), "\(channel)")
        }
        // A build that is not dev-channel ignores the key whatever its process environment.
        if BuildEnvironment.current != .dev { #expect(!InklingToolReasoningHold.labLocal) }
    }

    /// With the seam on, a local request's hold decision is a coordinator request's.
    @Test func theLabSeamMakesALocalRequestHoldAsACoordinatorOneDoes() throws {
        let auto = try Self.prepared()
        let local = Self.applies(auto, coordinator: false)
        let seam = Self.applies(auto, coordinator: false || true)
        let coordinator = Self.applies(auto, coordinator: true)
        #expect(!local)
        #expect(seam == coordinator)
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
        let held = gate.holds(Self.thought("a"))
        let released = gate.release()
        let expired = gate.expire(now: .now + .seconds(60))
        #expect(!held)
        #expect(released.isEmpty)
        #expect(expired.isEmpty)
    }

    @Test func theThoughtLeavesInOrderWithTheFirstOtherEvent() {
        let start = ContinuousClock.now
        var gate = InklingToolReasoningHold.Gate(releaseAt: start + .seconds(8))
        let first = gate.holds(Self.thought("Let me "))
        let second = gate.holds(Self.thought("check."))
        #expect(first)
        #expect(second)
        // Only reasoning alone is held: the heartbeat's empty thought, answer
        // text and calls are not.
        let heartbeat = gate.holds(InklingWithheldReasoningHeartbeat.event)
        let answer = gate.holds(.content("Sunny."))
        #expect(!heartbeat)
        #expect(!answer)
        #expect(gate.holding)
        let early = gate.expire(now: start + .seconds(7))
        #expect(early.isEmpty, "before its time")
        let released = gate.release()
        #expect(released == [Self.thought("Let me check.")])
        #expect(!gate.holding)
        // After the hold, a thought streams as before.
        let later = gate.holds(Self.thought("More."))
        let none = gate.release()
        #expect(!later)
        #expect(none.isEmpty)
    }

    @Test func theHoldsTimeEndsIt() {
        let start = ContinuousClock.now
        var gate = InklingToolReasoningHold.Gate(releaseAt: start + .seconds(8))
        let held = gate.holds(Self.thought("Thinking"))
        let expired = gate.expire(now: start + .seconds(8))
        #expect(held)
        #expect(expired == [Self.thought("Thinking")])
        #expect(!gate.holding)
        let after = gate.holds(Self.thought(" on"))
        let again = gate.expire(now: start + .seconds(9))
        #expect(!after)
        #expect(again.isEmpty)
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
        let unheldHolds = unheld.holds(Self.thought("The user wants the weather."))
        #expect(!unheldHolds)
        try ToolConstraintValidation.validate([offSchema], prepared: prepared, responseStarted: true)
    }
}
