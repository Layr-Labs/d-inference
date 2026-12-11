// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A Qwen4-35B-A3B request's tool-call checks assert a string's `format` and a
/// non-literal `pattern` as OpenRouter's validator does, whatever
/// `DARKBLOOM_TOOL_ARGUMENT_FORMATS` and `DARKBLOOM_TOOL_PATTERN_REGEX` say
/// (`Qwen4ToolArgumentChecks`). Other models keep the two global switches.
@Suite("Qwen4 tool arguments: format and pattern asserted as the listing's validator does")
struct Qwen4ToolArgumentChecksTests {
    /// One `auto` tool `book` with one string property; `strict` keeps its calls checked
    /// (`Prepared.returnsAutoCallsAsGenerated(afterResponseStarted:)`).
    static func prepared(
        modelType: String, property: String, strict: Bool = true
    ) throws -> (ToolChoicePromptPolicy.Prepared, OpenAIChatCompletionRequest) {
        let strictField = strict ? #","strict":true"# : ""
        let tools = #","tools":[{"type":"function","function":{"name":"book""# + strictField
            + #","parameters":{"type":"object","properties":{"v":"# + property + #"},"required":["v"]}}}]"#
        let json = #"{"model":"qwen4-35b-a3b","stream":true,"tool_choice":"auto","messages":[{"role":"user","content":"Book it."}]"#
            + tools + "}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        // The coordinator path's declarations as sent, which `auto` calls are checked against.
        prepared.declaredTools = request.tools
        return (prepared, request)
    }

    static let dateProperty = #"{"type":"string","format":"date"}"#
    /// In `JSPatternRegex`'s subset (`JSPatternRegexTests`: `^[a-z]+$`); not a literal pattern.
    static let lowercaseProperty = #"{"type":"string","pattern":"^[a-z]+$"}"#

    static func call(_ value: String) -> ToolCall {
        ToolCall(function: .init(name: "book", arguments: ["v": .string(value)]))
    }

    // MARK: what the global switches leave unchecked

    /// A Qwen4 call's `format` is asserted with `DARKBLOOM_TOOL_ARGUMENT_FORMATS` off.
    @Test func aQwen4CallWithABadDateIsRefusedWithTheGlobalFormatSwitchOff() throws {
        let (prepared, _) = try Self.prepared(modelType: "qwen4_moe", property: Self.dateProperty)
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
        }
    }

    /// A Qwen4 call's non-literal `pattern` is decided with `DARKBLOOM_TOOL_PATTERN_REGEX` off.
    @Test func aQwen4CallBreakingANonLiteralPatternIsRefusedWithTheRegexSwitchOff() throws {
        let (prepared, _) = try Self.prepared(modelType: "qwen4_moe_text", property: Self.lowercaseProperty)
        JSPatternRegex.$override.withValue(false) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([Self.call("abc1")], prepared: prepared, responseStarted: false)
            }
        }
    }

    /// The telemetry count of calls returned as generated sees a Qwen4 bad format,
    /// as the listing would count it.
    @Test func aQwen4BadDateReturnedAsGeneratedBreaksItsDeclaration() throws {
        let (prepared, _) = try Self.prepared(modelType: "qwen4_moe", property: Self.dateProperty, strict: false)
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(ToolConstraintValidation.breaksDeclaration(Self.call("next Tuesday"), prepared: prepared))
        }
    }

    // MARK: controls, unchanged by the Qwen4 checks

    /// Gemma 4 has its own checks (`GemmaToolArgumentChecksTests`); Qwen 3.5 keeps the global switches.
    @Test func otherModelsKeepTheGlobalSwitches() throws {
        let (prepared, _) = try Self.prepared(modelType: "qwen3_5_moe", property: Self.dateProperty)
        try ToolConstraintValidation.$checksFormats.withValue(false) {
            try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
        }
        ToolConstraintValidation.$checksFormats.withValue(true) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
        }
    }

    @Test func aQwen4CallWithinItsFormatAndPatternPasses() throws {
        let (dated, _) = try Self.prepared(modelType: "qwen4_moe", property: Self.dateProperty)
        let (patterned, _) = try Self.prepared(modelType: "qwen4_moe", property: Self.lowercaseProperty)
        try ToolConstraintValidation.validate([Self.call("2026-12-03")], prepared: dated, responseStarted: false)
        try ToolConstraintValidation.validate([Self.call("abc")], prepared: patterned, responseStarted: false)
    }

    /// Response-format validation is not wrapped: `satisfies` keeps the global switch.
    @Test func responseFormatValidationKeepsTheGlobalSwitch() {
        let schema: MLXLMCommon.JSONValue = .object(["type": .string("object"),
            "properties": .object(["v": .object(["type": .string("string"), "format": .string("date")])])])
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(ToolConstraintValidation.satisfies(.object(["v": .string("next Tuesday")]), jsonSchema: schema))
        }
    }

    /// No argument text in the refusal: the reason code only.
    @Test func theRefusalCarriesNoArgumentText() throws {
        let (prepared, _) = try Self.prepared(modelType: "qwen4_moe", property: Self.dateProperty)
        do {
            try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            Issue.record("expected a refusal")
        } catch {
            #expect(!String(describing: error).contains("next Tuesday"))
        }
    }

    // MARK: the switch

    @Test func theSwitchIsOnUnlessTurnedOffAndIsAReviewedKillSwitch() {
        let key = Qwen4ToolArgumentChecks.environmentKey
        #expect(key == "DARKBLOOM_QWEN4_TOOL_ARGUMENT_CHECKS")
        let entry = Qwen4KillSwitches.byKey[key]
        #expect(entry?.restore == .offWord)
        #expect(entry?.changesCapacity == false)
        #expect(entry?.onByDefault == true)
        // Its restoring value and its default keep the reviewed serving profile.
        #expect(Qwen4KillSwitches.keepsServingProfile(key: key, value: "0"))
        #expect(Qwen4KillSwitches.keepsServingProfile(key: key, value: "1"))
        // The plist carries only the restoring value (`LaunchAgent.passthroughEnvironment`).
        #expect(Qwen4KillSwitches.passthrough(from: [key: "0"]) == [key: "0"])
        #expect(Qwen4KillSwitches.passthrough(from: [key: "1"]).isEmpty)
        for (raw, on) in [(nil, true), ("", true), ("1", true), (" On ", true), ("0", false), ("off", false),
                          (" FALSE ", false), ("no", false)] as [(String?, Bool)] {
            #expect(InklingToolHeartbeatHold.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        #expect(Qwen4ToolArgumentChecks.applies(modelType: "qwen4_moe", enabled: true))
        #expect(Qwen4ToolArgumentChecks.applies(modelType: "qwen4_moe_text", enabled: true))
        #expect(!Qwen4ToolArgumentChecks.applies(modelType: "qwen4_moe", enabled: false))
        for other in ["gemma4", "qwen3_5_moe", "qwen4_exp"] as [String] {
            #expect(!Qwen4ToolArgumentChecks.applies(modelType: other, enabled: true), "\(other)")
        }
        #expect(!Qwen4ToolArgumentChecks.applies(modelType: nil, enabled: true))
    }

    /// Switched off, a Qwen4 request is checked exactly as in 0.10.24: the two global switches decide.
    @Test func switchedOffAQwen4RequestIsCheckedAsBefore() throws {
        try Qwen4ToolArgumentChecks.$enabled.withValue(false) {
            let (prepared, _) = try Self.prepared(modelType: "qwen4_moe", property: Self.dateProperty)
            #expect(!prepared.assertsArgumentFormats)
            try ToolConstraintValidation.$checksFormats.withValue(false) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
            ToolConstraintValidation.$checksFormats.withValue(true) {
                #expect(throws: (any Error).self) {
                    try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
                }
            }
        }
    }
}
