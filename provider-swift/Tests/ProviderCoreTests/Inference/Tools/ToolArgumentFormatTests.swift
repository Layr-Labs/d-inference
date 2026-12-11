// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// With `DARKBLOOM_TOOL_ARGUMENT_FORMATS` on (off by default), the tool-call
/// check asserts a string argument's `format` as OpenRouter's validator does
/// (`ToolConstraintValidation.formatAssertionSatisfied`).
@Suite("Tool arguments: string formats asserted when switched on")
struct ToolArgumentFormatTests {
    static func schema(_ format: String) -> MLXLMCommon.JSONValue {
        .object(["type": .string("object"),
                 "properties": .object(["when": .object(["type": .string("string"), "format": .string(format)])]),
                 "required": .array([.string("when")])])
    }

    static func arguments(_ value: String) -> MLXLMCommon.JSONValue { .object(["when": .string(value)]) }

    @Test func theSwitchIsOffUnlessSetOnAndReachesTheLaunchdJob() {
        let key = ToolConstraintValidation.formatsEnvironmentKey
        #expect(key == "DARKBLOOM_TOOL_ARGUMENT_FORMATS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        for (raw, on) in [(nil, false), ("", false), ("0", false), ("off", false), ("1", true), (" On ", true),
                          ("true", true), ("YES", true)] as [(String?, Bool)] {
            #expect(InklingAutoCallRetry.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[key] == nil { #expect(!ToolConstraintValidation.checksFormats) }
    }

    /// As format.ts judges each value (`CfworkerFormat`, `CfworkerFormatTests`):
    /// an offset needs its colon, and `time` needs a zone.
    @Test func eachFormatIsJudgedAsOpenRouterJudgesIt() {
        let cases: [(String, String, Bool)] = [
            ("2026-12-03T17:10:13Z", "date-time", true), ("2026-12-03t17:10:13.123+05:30", "date-time", true),
            ("2026-12-03 17:10:13+05:30", "date-time", true), ("2026-12-03 17:10:13+0530", "date-time", false),
            ("2026-12-03", "date-time", false),
            ("tomorrow at 5", "date-time", false), ("2026-12-03", "date", true), ("12/03/2026", "date", false),
            ("17:10:13Z", "time", true), ("17:10:13", "time", false), ("5pm", "time", false),
            ("a.b+c@example.co.uk", "email", true), ("bob at example", "email", false),
            ("123e4567-e89b-12d3-a456-426614174000", "uuid", true), ("123e4567", "uuid", false),
            ("192.168.0.1", "ipv4", true), ("256.1.1.1", "ipv4", false),
            ("https://example.com/a?b=c", "uri", true), ("mailto:x@y", "uri", true), ("example.com", "uri", false),
            ("२०२६-12-03", "date", false),
        ]
        for (value, format, valid) in cases {
            #expect(ToolConstraintValidation.formatAssertionSatisfied(value, format: format) == valid, "\(format) \(value)")
        }
        // Formats outside the table, and oversized values, are not asserted.
        #expect(ToolConstraintValidation.formatAssertionSatisfied("anything", format: "color") == nil)
        let huge = String(repeating: "a", count: 5 * 1024)
        #expect(ToolConstraintValidation.formatAssertionSatisfied(huge, format: "date") == nil)
    }

    @Test func aBadFormatIsRefusedOnlyWithTheSwitchOn() {
        let schema = Self.schema("date")
        let bad = Self.arguments("next Tuesday"), good = Self.arguments("2026-12-03")
        let offBad = ToolConstraintValidation.$checksFormats.withValue(false) {
            ToolConstraintValidation.satisfies(bad, jsonSchema: schema)
        }
        let onBad = ToolConstraintValidation.$checksFormats.withValue(true) {
            ToolConstraintValidation.satisfies(bad, jsonSchema: schema)
        }
        let onGood = ToolConstraintValidation.$checksFormats.withValue(true) {
            ToolConstraintValidation.satisfies(good, jsonSchema: schema)
        }
        let onUnknown = ToolConstraintValidation.$checksFormats.withValue(true) {
            ToolConstraintValidation.satisfies(bad, jsonSchema: Self.schema("color"))
        }
        #expect(offBad, "off: format is not asserted, as in 0.10.20")
        #expect(!onBad)
        #expect(onGood)
        #expect(onUnknown, "an unknown format stays unasserted")
    }

    /// Gemma 4's `auto` call check refuses such a call before the response
    /// starts, as it refuses any other schema mismatch.
    @Test func gemmasAutoCallCheckRefusesABadFormatWithTheSwitchOn() throws {
        let tools = #","tools":[{"type":"function","function":{"name":"book","parameters":{"type":"object","properties":{"when":{"type":"string","format":"date"}},"required":["when"]}}}]"#
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":"auto","messages":[{"role":"user","content":"Book it."}]"#
            + tools + "}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        prepared.validatesAutoCallsBeforeStart = true
        // The coordinator path's declarations as sent, which `auto` calls are checked against.
        prepared.declaredTools = request.tools
        let call = ToolCall(function: .init(name: "book", arguments: ["when": .string("next Tuesday")]))
        // Off means both: the global format switch and Gemma 4's own argument
        // checks (`GemmaToolArgumentChecks`, on by default), as in 0.10.25.
        var preparedOff = try GemmaToolArgumentChecks.$enabled.withValue(false) {
            try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        }
        preparedOff.validatesAutoCallsBeforeStart = true
        preparedOff.declaredTools = request.tools
        try ToolConstraintValidation.$checksFormats.withValue(false) {
            try ToolConstraintValidation.validate([call], prepared: preparedOff, responseStarted: false)
        }
        // Gemma 4's own checks alone assert the format, whatever the global switch says.
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([call], prepared: prepared, responseStarted: false)
            }
        }
        ToolConstraintValidation.$checksFormats.withValue(true) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([call], prepared: prepared, responseStarted: false)
            }
        }
    }
}
