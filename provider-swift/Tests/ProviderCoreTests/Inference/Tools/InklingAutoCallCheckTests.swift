// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// Inkling 2 `auto` calls are checked like `strict` ones until the response
/// starts (`InklingAutoCallCheck`).
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Inkling auto calls: checked before the response starts", .toolCallSchemaGuardOff)
struct InklingAutoCallCheckTests {
    static let inkling = Inkling2ModelIdentity.modelType
    static let tools = #","tools":[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"location":{"type":"string"}},"required":["location"]}}}]"#

    static func prepared(checked: Bool) throws -> ToolChoicePromptPolicy.Prepared {
        let json = #"{"model":"m","messages":[{"role":"user","content":"Weather in Paris?"}]"# + tools + "}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: inkling)
        prepared.validatesAutoCallsBeforeStart = checked
        return prepared
    }

    static func call(_ name: String, _ arguments: [String: MLXLMCommon.JSONValue]) -> ToolCall {
        ToolCall(function: .init(name: name, arguments: arguments))
    }

    @Test func theSwitchIsOnUnlessSetOffAndOnlyForInkling() {
        #expect(InklingAutoCallCheck.environmentKey == "DARKBLOOM_INKLING_AUTO_CALL_CHECK")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(InklingAutoCallCheck.environmentKey))
        #expect(InklingAutoCallCheck.applies(modelType: Self.inkling, enabled: true))
        #expect(!InklingAutoCallCheck.applies(modelType: "qwen3_5", enabled: true))
        #expect(!InklingAutoCallCheck.applies(modelType: Self.inkling, enabled: false))
    }

    @Test func aBreakingCallIsRefusedOnlyBeforeTheResponseStarts() throws {
        let checked = try Self.prepared(checked: true)
        let unchecked = try Self.prepared(checked: false)
        let good = Self.call("get_weather", ["location": .string("Paris")])
        let undeclared = Self.call("get_time", ["zone": .string("CET")])
        let offSchema = Self.call("get_weather", ["location": .int(3)])

        // As before without the check: returned as generated, started or not.
        #expect(unchecked.returnsAutoCallsAsGenerated(afterResponseStarted: false))
        for bad in [undeclared, offSchema] {
            try ToolConstraintValidation.validate([bad], prepared: unchecked, responseStarted: false)
        }

        // Checked: refused while nothing left, as generated once started.
        #expect(!checked.returnsAutoCallsAsGenerated(afterResponseStarted: false))
        #expect(checked.returnsAutoCallsAsGenerated(afterResponseStarted: true))
        #expect(checked.returnsAutoCallsAsGenerated, "the request's own kind is unchanged")
        try ToolConstraintValidation.validate([good], prepared: checked, responseStarted: false)
        for bad in [undeclared, offSchema] {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: false)
            }
            try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: true)
        }
    }
}
