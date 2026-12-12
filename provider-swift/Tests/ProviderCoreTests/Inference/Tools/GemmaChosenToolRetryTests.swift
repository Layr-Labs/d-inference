// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Gemma 4's one same-Mac retry held to the schema of the function a refused
/// call chose (`GemmaChosenToolRetry`), for a request whose declared tools as
/// a whole have no compiled form.
@Suite("Gemma tool calls: one retry on the function the refused call chose", .serialized)
struct GemmaChosenToolRetryTests {
    static let switches: Set<String> = [GemmaChosenToolRetry.environmentKey, GemmaAutoCallCheck.environmentKey]

    /// `resize_image` compiles as written; `send_message` (a union of a string
    /// with an email format and an object) does not, so the list as a whole
    /// has no compiled form.
    static let tools = #"[{"type":"function","function":{"name":"resize_image","parameters":{"type":"object","properties":{"width":{"type":"integer"},"height":{"type":"integer"},"keep_aspect":{"type":"boolean"}},"required":["width","height"],"additionalProperties":false}}},"#
        + #"{"type":"function","function":{"name":"send_message","parameters":{"type":"object","properties":{"to":{"anyOf":[{"type":"string","format":"email"},{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}]},"body":{"type":"string"}},"required":["to","body"]}}}]"#

    static func prepared(modelType: String = "gemma4") throws
        -> (ToolChoicePromptPolicy.Prepared, OpenAIChatCompletionRequest)
    {
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":"auto","messages":[{"role":"user","content":"Resize it to 1920 by 1080."}],"tools":"#
            + tools + "}"
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        request.streamToolCallDeltas = true
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.clientStreams = true
        prepared.validatesAutoCallsBeforeStart = true
        return (prepared, request)
    }

    static func resize(_ arguments: [String: MLXLMCommon.JSONValue]) -> ToolCall {
        ToolCall(function: .init(name: "resize_image", arguments: arguments))
    }

    static let extraKey = resize(["width": .int(1920), "height": .int(1080), "keep_ratio": .bool(true)])
    static let valid = resize(["width": .int(1920), "height": .int(1080), "keep_aspect": .bool(true)])

    @Test func theSwitchIsOffUnlessSetToOne() {
        if ProcessInfo.processInfo.environment[GemmaChosenToolRetry.environmentKey] == nil {
            #expect(!GemmaChosenToolRetry.enabled)
        }
        #expect(GemmaChosenToolRetry.environmentKey == "DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY")
    }

    /// The retry narrows only the grammar and the allowed names: the prompt
    /// renders exactly as the first attempt's, with no added instruction.
    @Test func theRetryKeepsThePromptAndNarrowsTheGrammarToTheChosenFunction() throws {
        let (prepared, _) = try Self.prepared()
        #expect(InklingAutoCallRetry.forced(prepared) == nil, "the list as a whole does not compile")
        let forced = try #require(InklingAutoCallRetry.forced(prepared, only: "resize_image"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(forced.messages) == encoder.encode(prepared.messages), "no added instruction")
        #expect(forced.tools?.map(\.function.name) == prepared.tools?.map(\.function.name), "every tool still renders")
        #expect(forced.mode == .required)
        #expect(forced.allowedToolNames == ["resize_image"])
        #expect(forced.compiledTools?.map(\.name) == ["resize_image"])
        #expect(forced.assertsArgumentFormats == prepared.assertsArgumentFormats)
        #expect(InklingAutoCallRetry.forced(prepared, only: "send_message") == nil,
                "a string-or-object union neither compiles nor widens")
        #expect(InklingAutoCallRetry.forced(prepared, only: "rotate_image") == nil, "not declared")
    }

    /// Where the grammar cannot hold the chosen schema as written (a `format`),
    /// the retry holds its widened schema, and the call leaves whole and is
    /// checked against the schema as sent: a miss the grammar let through is
    /// refused, never left as generated.
    @Test func aWidenedChosenSchemaIsCheckedAsSentBeforeItLeaves() throws {
        let (prepared, _) = try GemmaToolArgumentChecksTests.prepared(
            property: GemmaToolArgumentChecksTests.dateProperty)
        #expect(InklingAutoCallRetry.forced(prepared) == nil)
        let forced = try #require(InklingAutoCallRetry.forced(prepared, only: "book"))
        #expect(forced.forcedSchemaWidened)
        #expect(forced.checksForcedCallsBeforeStart, "leaves whole and is checked before the response starts")
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: forced, responseStarted: false)
        }
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("2026-12-11")], prepared: forced, responseStarted: false)
        // Without the format checks, nothing would refuse the widened call: no widening.
        let unchecked = try GemmaToolArgumentChecks.$enabled.withValue(false) {
            try GemmaToolArgumentChecksTests.prepared(property: GemmaToolArgumentChecksTests.dateProperty).0
        }
        #expect(InklingAutoCallRetry.forced(unchecked, only: "book") == nil)
    }

    /// Under the retry, only the chosen function with arguments its schema
    /// takes passes; an extra key or another function is refused.
    @Test func theRetryRefusesAnExtraKeyAndAnotherFunction() throws {
        let (prepared, _) = try Self.prepared()
        let forced = try #require(InklingAutoCallRetry.forced(prepared, only: "resize_image"))
        try ToolConstraintValidation.validate([Self.valid], prepared: forced, responseStarted: false)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([Self.extraKey], prepared: forced, responseStarted: false)
        }
        let other = ToolCall(function: .init(name: "send_message",
            arguments: ["to": .string("a@example.com"), "body": .string("hi")]))
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([other], prepared: forced, responseStarted: false)
        }
    }

    @Test func admissionNeedsAGemmaListThatDoesNotCompileAsAWhole() throws {
        let (prepared, request) = try Self.prepared()
        func admits(_ prepared: ToolChoicePromptPolicy.Prepared, modelType: String = "gemma4",
                    switches: Set<String> = GemmaChosenToolRetryTests.switches) -> Bool {
            MultiModelBatchSchedulerEngine.admitsChosenToolRetry(
                prepared: prepared, request: request, modelType: modelType, logprobs: false, switches: switches)
        }
        #expect(admits(prepared))
        #expect(!admits(prepared, switches: [GemmaAutoCallCheck.environmentKey]), "the switch is off")
        #expect(!admits(prepared, modelType: "qwen4_moe"))
        let (compiled, _) = try GemmaToolArgumentChecksTests.prepared(property: #"{"type":"string"}"#)
        #expect(!admits(compiled), "a list that compiles keeps the grammar retry")
    }

    /// The first attempt's checks name the one declared function a refused
    /// call chose; a format-alone miss, two calls or an undeclared name do not.
    @Test func theRowLearnsTheChosenFunction() throws {
        var (prepared, _) = try Self.prepared()
        let row = InklingAutoCallRetry.Row()
        row.allowChosenToolRetry()
        prepared.autoCallRow = row
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([Self.extraKey], prepared: prepared, responseStarted: false)
        }
        #expect(row.chosenToolRefusal == "resize_image")
        let badEmail = ToolCall(function: .init(name: "send_message",
            arguments: ["to": .string("not an address"), "body": .string("hi")]))
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([badEmail], prepared: prepared, responseStarted: false)
        }
        #expect(row.chosenToolRefusal == nil, "a format-alone miss is the resample's")
        let undeclared = ToolCall(function: .init(name: "rotate_image", arguments: [:]))
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([undeclared], prepared: prepared, responseStarted: false)
        }
        #expect(row.chosenToolRefusal == nil, "an undeclared function")
        try ToolConstraintValidation.validate([Self.valid], prepared: prepared, responseStarted: false)
        #expect(row.chosenToolRefusal == nil, "a passing check clears the note")
    }

    /// The client sees only the retried call: run 1's thought, held by the
    /// Gemma hold, and its refused call never reach the stream. The retry
    /// writes no thought, only the call to the chosen function.
    @Test func theClientSeesOnlyTheChosenToolRetry() async throws {
        let thought = ["<|channel>thought\nRUN-ONE thinks", " about the weather.<channel|>"]
        let refused = "<|tool_call>call:get_weather{days:3}<tool_call|>"
        let first = try await GemmaFormatResampleTests.heldAndRefused(thought + [refused])
        let retried = MLXServerGenerationEvent.content("RUN-TWO call to the chosen function")
        let spliced = InklingAutoCallRetry.splice(first: first, retryable: InklingAutoCallRetry.isRetryable) {
            GemmaFormatResampleTests.stream([retried], failing: false)
        }
        let seen = await GemmaFormatResampleTests.read(spliced)
        #expect(seen.error == nil)
        #expect(seen.text.contains("RUN-TWO"))
        #expect(!seen.text.contains("RUN-ONE"), "run 1's thought never left")
        #expect(!seen.text.contains("get_weather"), "run 1's refused call never left")
    }

    /// The retry's policy: `required` over the chosen function alone; refused
    /// when the switch is off or the function's schema does not compile.
    @Test func theRetryPolicyIsServedForTheChosenFunctionOnly() throws {
        let (_, request) = try Self.prepared()
        func policy(_ name: String, switches: Set<String> = GemmaChosenToolRetryTests.switches) throws
            -> ToolChoicePromptPolicy.Prepared
        {
            try MultiModelBatchSchedulerEngine.servingToolPolicy(
                request, modelType: "gemma4", controls: ChatTemplateControls(),
                allowInternalSchemaMetadata: true, glm5PairPostValidation: false,
                attempt: .retryChosen(name), switches: switches)
        }
        let served = try policy("resize_image")
        #expect(served.mode == .required && served.allowedToolNames == ["resize_image"])
        #expect(served.autoCallRow == nil, "a retry is never retried")
        #expect(throws: (any Error).self) { _ = try policy("send_message") }
        #expect(throws: (any Error).self) { _ = try policy("resize_image", switches: [GemmaAutoCallCheck.environmentKey]) }
    }
}
