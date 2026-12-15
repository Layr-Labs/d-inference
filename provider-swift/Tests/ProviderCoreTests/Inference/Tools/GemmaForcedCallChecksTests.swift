// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A forced Gemma 4 call whose schema the tool grammar could not hold as sent
/// (uncompiled, or widened by `ForcedToolWiden`) is held to the schema as sent
/// while nothing has left when its checks assert formats
/// (`ToolChoicePromptPolicy.Prepared.checksForcedCallsBeforeStart`): it does
/// not stream, and a call that is not `strict` is checked too.
@Suite("Gemma forced calls: held to the schema as sent before the response starts")
struct GemmaForcedCallChecksTests {
    /// One tool `book` with one required property `v`, forced by `choice`.
    static func prepared(
        modelType: String = "gemma4", property: String, choice: String = #""required""#, strict: Bool = false
    ) throws -> ToolChoicePromptPolicy.Prepared {
        let strictField = strict ? #","strict":true"# : ""
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":"# + choice
            + #","messages":[{"role":"user","content":"Book it."}],"tools":[{"type":"function","function":{"name":"book""#
            + strictField + #","parameters":{"type":"object","properties":{"v":"# + property
            + #"},"required":["v"]}}}]}"#
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        request.streamToolCallDeltas = true
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.clientStreams = true
        return prepared
    }

    static let named = #"{"type":"function","function":{"name":"book"}}"#

    @Test func aForcedUncompiledGemmaCallIsHeldWhenItsChecksAssertFormats() throws {
        for choice in [#""required""#, Self.named] {
            let prepared = try Self.prepared(property: GemmaToolArgumentChecksTests.dateProperty, choice: choice)
            #expect(prepared.forcedSchemaWidened || prepared.forcedSchemaUncompiled, "a format has no compiled form")
            #expect(prepared.assertsGemmaArgumentFormats)
            #expect(prepared.checksForcedCallsBeforeStart, "\(choice)")
        }
        // A compiled forced call, an `auto` call and another model keep today's path.
        #expect(!(try Self.prepared(property: #"{"type":"string"}"#)).checksForcedCallsBeforeStart)
        #expect(!(try Self.prepared(property: GemmaToolArgumentChecksTests.dateProperty, choice: #""auto""#))
            .checksForcedCallsBeforeStart)
        #expect(!(try Self.prepared(modelType: "qwen4_moe", property: GemmaToolArgumentChecksTests.dateProperty))
            .checksForcedCallsBeforeStart)
    }

    /// Before anything left, a non-strict forced call that misses a format
    /// the grammar dropped is refused with the schema reason and no argument
    /// text; one within it passes.
    @Test func aForcedCallMissingItsFormatIsRefusedBeforeTheResponseStarts() throws {
        let prepared = try Self.prepared(property: GemmaToolArgumentChecksTests.dateProperty)
        do {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: prepared, responseStarted: false)
            Issue.record("expected a refusal")
        } catch let failure as MultiModelBatchSchedulerEngineError {
            guard case .toolChoiceViolation(let reason) = failure else {
                Issue.record("expected a tool-choice violation, got \(failure)")
                return
            }
            #expect(reason == ToolNoncomplianceCheck.schemaViolation, "the same reason as (a)'s auto check")
            #expect(!reason.contains("next Tuesday"), "no argument text")
        }
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("2026-12-11")], prepared: prepared, responseStarted: false)
    }

    /// Once the response started, or with the checks off, the call leaves as
    /// generated, as today; a `strict` call is checked as today.
    @Test func otherwiseTheForcedPathIsTodays() throws {
        let prepared = try Self.prepared(property: GemmaToolArgumentChecksTests.dateProperty)
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: prepared, responseStarted: true)
        let off = try GemmaToolArgumentChecks.$enabled.withValue(false) {
            try Self.prepared(property: GemmaToolArgumentChecksTests.dateProperty)
        }
        #expect(!off.checksForcedCallsBeforeStart)
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: off, responseStarted: false)
        let strict = try Self.prepared(property: GemmaToolArgumentChecksTests.dateProperty, strict: true)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("next Tuesday")], prepared: strict, responseStarted: false)
        }
    }

    /// A pattern the grammar dropped is held to as well.
    @Test func aForcedCallBreakingItsPatternIsRefusedBeforeTheResponseStarts() throws {
        let prepared = try Self.prepared(property: GemmaToolArgumentChecksTests.lowercaseProperty)
        #expect(prepared.checksForcedCallsBeforeStart)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(
                [GemmaToolArgumentChecksTests.call("abc1")], prepared: prepared, responseStarted: false)
        }
        try ToolConstraintValidation.validate(
            [GemmaToolArgumentChecksTests.call("abc")], prepared: prepared, responseStarted: false)
    }
}
