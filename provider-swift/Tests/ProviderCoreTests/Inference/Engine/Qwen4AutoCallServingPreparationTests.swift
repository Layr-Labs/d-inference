// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A Qwen4-35B-A3B `tool_choice` `auto` request through the ENGINE's own
/// serving preparation (`MultiModelBatchSchedulerEngine.servingToolPolicy`,
/// `admitsAutoCallRetry`, `wrapsAutoCallRetry`): the engine-level test the
/// Qwen4 tool-call check and retry ship behind.
///
/// With the shipped switches (no auto-call key in the environment, as CI runs)
/// a Qwen4 `auto` call is checked before the response starts, a refused one is
/// served once more on this Mac as a `required` call, and the first attempt
/// records its row for that retry. With every switch off, Qwen4 is served as
/// before. The helpers are file-local on purpose.
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Qwen4 auto calls through the engine's serving preparation", .toolCallSchemaGuardOff)
struct Qwen4AutoCallServingPreparationTests {
    static let tools = #","tools":[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"location":{"type":"string"},"days":{"type":"integer"}},"required":["location","days"],"additionalProperties":false}}}]"#

    static func request(model: String = "qwen4-35b-a3b", choice: String = "auto") throws -> OpenAIChatCompletionRequest {
        let json = #"{"model":""# + model + #"","stream":true,"tool_choice":""# + choice
            + #"","messages":[{"role":"user","content":"Weather in Paris?"}]"# + tools + "}"
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        request.streamToolCallDeltas = true
        return request
    }

    static func call(_ arguments: [String: MLXLMCommon.JSONValue]) -> ToolCall {
        ToolCall(function: .init(name: "get_weather", arguments: arguments))
    }

    /// The policy the engine's serving path prepares, as the engine calls it.
    static func prepared(
        _ request: OpenAIChatCompletionRequest, modelType: String = "qwen4_moe",
        attempt: InklingAutoCallRetry.Attempt? = nil, switches: Set<String>? = nil
    ) throws -> ToolChoicePromptPolicy.Prepared {
        try MultiModelBatchSchedulerEngine.servingToolPolicy(
            request, modelType: modelType, controls: ChatTemplateControls(),
            allowInternalSchemaMetadata: true, glm5PairPostValidation: false,
            attempt: attempt, switches: switches)
    }

    /// No auto-call or forced-tools key in this process's environment: every
    /// family reads its shipped default.
    static var shippedSwitches: Bool {
        !ProcessInfo.processInfo.environment.keys.contains {
            $0.hasPrefix("DARKBLOOM_") && ($0.contains("AUTO_CALL") || $0.contains("FORCED_TOOLS"))
        }
    }

    // MARK: RED before the Qwen4 check and retry; GREEN with them on by default.

    @Test(arguments: ["qwen4_moe", "qwen4_moe_text"])
    func withTheShippedSwitchesAQwen4AutoCallIsCheckedBeforeTheResponseStarts(modelType: String) throws {
        try #require(Self.shippedSwitches, "an auto-call key is set in this environment")
        let prepared = try Self.prepared(Self.request(), modelType: modelType)
        #expect(prepared.mode == .auto)
        #expect(prepared.validatesAutoCallsBeforeStart)
        // A call that breaks its declaration is refused while nothing has left ...
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([Self.call(["days": .int(3)])], prepared: prepared, responseStarted: false)
        }
        // ... and leaves as generated once the response has started.
        try ToolConstraintValidation.validate([Self.call(["days": .int(3)])], prepared: prepared, responseStarted: true)
    }

    @Test func withTheShippedSwitchesARefusedQwen4CallIsServedOnceMoreAsARequiredCall() throws {
        try #require(Self.shippedSwitches, "an auto-call key is set in this environment")
        let request = try Self.request()
        let retried = try Self.prepared(request, attempt: .retry)
        #expect(retried.mode == .required)
        #expect(retried.tools?.map(\.function.name) == ["get_weather"])
    }

    @Test func withTheShippedSwitchesAQwen4FirstAttemptRecordsItsRowForTheRetry() throws {
        try #require(Self.shippedSwitches, "an auto-call key is set in this environment")
        let request = try Self.request()
        let first = try Self.prepared(request)
        #expect(MultiModelBatchSchedulerEngine.wrapsAutoCallRetry())
        #expect(MultiModelBatchSchedulerEngine.admitsAutoCallRetry(
            prepared: first, request: request, modelType: "qwen4_moe", logprobs: false))
    }

    // MARK: GREEN before and after (characterization of the seam).

    @Test func withEveryAutoCallSwitchOffQwen4IsServedAsBefore() throws {
        let request = try Self.request()
        let prepared = try Self.prepared(request, switches: [])
        #expect(!prepared.validatesAutoCallsBeforeStart)
        #expect(throws: InklingAutoCallRetry.NotRetried.self) {
            try Self.prepared(request, attempt: .retry, switches: [])
        }
        #expect(!MultiModelBatchSchedulerEngine.admitsAutoCallRetry(
            prepared: prepared, request: request, modelType: "qwen4_moe", logprobs: false, switches: []))
        #expect(!MultiModelBatchSchedulerEngine.wrapsAutoCallRetry(switches: []))
        try ToolConstraintValidation.validate([Self.call(["days": .int(3)])], prepared: prepared, responseStarted: false)
    }

    @Test func aQwen4RequestWithLogprobsNeverRecordsARetryRow() throws {
        let request = try Self.request()
        let first = try Self.prepared(request)
        #expect(!MultiModelBatchSchedulerEngine.admitsAutoCallRetry(
            prepared: first, request: request, modelType: "qwen4_moe", logprobs: true))
    }

    @Test func theSeamDecidesGemmaAndInklingAsTheInlineCodeDid() throws {
        let gemma = try Self.request(model: "gemma-4-26b-qat-4bit")
        #expect(try Self.prepared(gemma, modelType: "gemma4").validatesAutoCallsBeforeStart
            == (InklingAutoCallCheck.applies(modelType: "gemma4") || GemmaAutoCallCheck.applies(modelType: "gemma4")))
        #expect(try Self.prepared(gemma, modelType: "gemma4", switches: [GemmaAutoCallCheck.environmentKey])
            .validatesAutoCallsBeforeStart)
        #expect(try !Self.prepared(gemma, modelType: "gemma4", switches: []).validatesAutoCallsBeforeStart)
        #expect(MultiModelBatchSchedulerEngine.wrapsAutoCallRetry()
            == (InklingAutoCallRetry.enabled || GemmaAutoCallRetry.enabled))
        #expect(MultiModelBatchSchedulerEngine.wrapsAutoCallRetry(switches: [GemmaAutoCallRetry.environmentKey]))
    }
}
