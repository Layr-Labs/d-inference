// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B `auto` calls are checked like `strict` ones until the
/// response starts (`Qwen4AutoCallCheck`).
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Qwen4 auto calls: checked before the response starts", .toolCallSchemaGuardOff)
struct Qwen4AutoCallCheckTests {
    static let key = "DARKBLOOM_QWEN4_AUTO_CALL_CHECK"

    static func request(choice: String = "auto") throws -> OpenAIChatCompletionRequest {
        let json = #"{"model":"qwen4-35b-a3b","stream":true,"tool_choice":""# + choice
            + #"","messages":[{"role":"user","content":"Weather in Paris?"}]"# + GemmaAutoCallCheckTests.tools + "}"
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        request.streamToolCallDeltas = true
        return request
    }

    /// The policy the serving path prepares, with the check as `Qwen4AutoCallCheck` decides it.
    static func prepared(_ request: OpenAIChatCompletionRequest, modelType: String = "qwen4_moe", checked: Bool) throws
        -> ToolChoicePromptPolicy.Prepared
    {
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.clientStreams = true
        prepared.validatesAutoCallsBeforeStart = Qwen4AutoCallCheck.applies(modelType: modelType, enabled: checked)
        return prepared
    }

    @Test func onlyQwen4AndOnUnlessSetOff() {
        #expect(Qwen4AutoCallCheck.environmentKey == Self.key)
        for modelType in ["qwen4_moe", "qwen4_moe_text", " QWEN4_MOE "] {
            #expect(Qwen4AutoCallCheck.applies(modelType: modelType, enabled: true), "\(modelType)")
            #expect(!Qwen4AutoCallCheck.applies(modelType: modelType, enabled: false), "\(modelType)")
        }
        for other in ["qwen4_exp", "qwen3_5_moe", "gemma4", Inkling2ModelIdentity.modelType] {
            #expect(!Qwen4AutoCallCheck.applies(modelType: other, enabled: true), "\(other)")
        }
        #expect(!Qwen4AutoCallCheck.applies(modelType: nil, enabled: true))
        if ProcessInfo.processInfo.environment[Self.key] == nil { #expect(Qwen4AutoCallCheck.enabled) }
    }

    @Test func aBreakingCallIsRefusedBeforeTheResponseStartsAndReturnedAfter() throws {
        let request = try Self.request()
        let checked = try Self.prepared(request, checked: true)
        let unchecked = try Self.prepared(request, checked: false)
        #expect(checked.validatesAutoCallsBeforeStart && !unchecked.validatesAutoCallsBeforeStart)
        try ToolConstraintValidation.validate(
            [GemmaAutoCallCheckTests.call(["location": .string("Paris"), "days": .int(3)])],
            prepared: checked, responseStarted: false)
        let breaking = [
            GemmaAutoCallCheckTests.call(["days": .int(3)]),
            GemmaAutoCallCheckTests.call(["location": .string("Paris"), "unit": .string("C")]),
            GemmaAutoCallCheckTests.call(["location": .string("Paris"), "days": .string("3")]),
        ]
        for bad in breaking {
            try ToolConstraintValidation.validate([bad], prepared: unchecked, responseStarted: false)
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: false)
            }
            try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: true)
        }
    }

    /// A refusal names its check, never the arguments.
    @Test func aRefusalCarriesNoArgumentText() throws {
        let checked = try Self.prepared(Self.request(), checked: true)
        let secret = "SECRET-ARGUMENT-7f3a"
        let bad = GemmaAutoCallCheckTests.call(["location": .string(secret), "unit": .string(secret)])
        do {
            try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: false)
            Issue.record("expected a refusal")
        } catch {
            #expect(!String(describing: error).contains(secret))
            #expect(!error.localizedDescription.contains(secret))
            #expect(classifyToolNoncomplianceCheck(error) != nil)
        }
    }

    /// With every auto-call switch off the Qwen4 path is 0.10.24's: no check, no retry, no hold.
    @Test func allThreeSwitchesOffServeQwen4AsBefore() throws {
        let request = try Self.request()
        let prepared = try Self.prepared(request, checked: false)
        #expect(!prepared.validatesAutoCallsBeforeStart)
        for modelType in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(!Qwen4AutoCallCheck.applies(modelType: modelType, enabled: false))
            #expect(!Qwen4AutoCallRetry.applies(modelType: modelType, enabled: false, checked: false))
            #expect(!Qwen4AutoCallRetry.applies(modelType: modelType, enabled: true, checked: false))
            #expect(!Qwen4AutoCallRetry.admits(prepared: prepared, request: request, modelType: modelType,
                logprobs: false, enabled: false, checked: false))
            #expect(!InklingToolReasoningHold.appliesToQwen4(prepared: prepared, qwen4Reasoning: true,
                servesCoordinator: true, withholdsReasoning: false, logprobs: false, enabled: false))
        }
        try ToolConstraintValidation.validate([GemmaAutoCallCheckTests.call(["days": .int(3)])],
            prepared: prepared, responseStarted: false)
    }
}
