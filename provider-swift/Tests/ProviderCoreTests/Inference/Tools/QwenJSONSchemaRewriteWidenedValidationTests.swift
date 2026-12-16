// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED` (default off): a
/// Qwen JSON answer whose grammar was widened from the caller's schema is
/// post-validated against the original schema, catching values the grammar
/// could not hold (`minimum`, `pattern`, `format`, required object members)
/// and truncated/invalid content. Off, widened answers stay never-refused.
@Suite("T5 fuzz: Qwen widened JSON response_format post-validation")
struct QwenJSONSchemaRewriteWidenedValidationTests {
    private typealias F = QwenAnswerFixture
    private static let key = QwenJSONSchemaRewrite.validateWidenedEnvironmentKey

    private func format(
        _ schema: String, validatesWidened: Bool, widens: Bool = true
    ) throws -> JSONAnswerFormat? {
        let responseFormat = try #require(try F.request(format: F.schemaFormat(schema)).responseFormat)
        return QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: F.profile, widens: widens,
            validatesWidened: validatesWidened)?.format
    }

    @Test func switchNameWordsAndLaunchAgentForwarding() {
        #expect(Self.key == "DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED")
        #expect(!QwenJSONSchemaRewrite.validatesWidened(environment: [:]))
        for on in ["1", "on", "true", "yes", " ON "] {
            #expect(QwenJSONSchemaRewrite.validatesWidened(environment: [Self.key: on]), "\(on)")
        }
        for off in ["", "0", "off", "false", "no", "maybe", " 0 "] {
            #expect(!QwenJSONSchemaRewrite.validatesWidened(environment: [Self.key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: "1", "UNRELATED": "x"]) == [Self.key: "1"])
    }

    @Test func relaxedWidenedAnswerIsValidatedOnlyWhenEnabled() throws {
        let schema = #"""
            {"type":"object","properties":{"age":{"type":"integer","minimum":0},
             "name":{"type":"string"}},"required":["age"],"additionalProperties":false}
            """#
        let answer = #"{"age":-5,"name":"x"}"#
        let valid = #"{"age":1,"name":"x"}"#

        let off = try #require(try format(schema, validatesWidened: false))
        #expect(off.checksOutput == false && off.originalSchema != nil)
        #expect(throws: Never.self) { try off.validate(content: answer, finishReason: "stop") }
        #expect(throws: Never.self) { try off.validate(content: "not json", finishReason: "stop") }
        #expect(throws: Never.self) { try off.validate(content: #"{"age":1"#, finishReason: "length") }

        let on = try #require(try format(schema, validatesWidened: true))
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: answer, finishReason: "stop") }
        #expect(throws: Never.self) { try on.validate(content: valid, finishReason: "stop") }
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: "not json", finishReason: "stop") }
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: #"{"age":1"#, finishReason: "length") }
        // The flag does not enable widening when the rewrite switch is off.
        #expect(try format(schema, validatesWidened: true, widens: false) == nil)
    }

    @Test func objectWidenedSchemaChecksRequiredMembersAndTypes() throws {
        let schema = #"""
            {"type":"object","properties":{"id":{"anyOf":[{"type":"string"},{"type":"integer"}]}},
             "required":["id"]}
            """#
        let off = try #require(try format(schema, validatesWidened: false))
        let on = try #require(try format(schema, validatesWidened: true))
        #expect(off.schema == nil && on.schema == nil)
        #expect(throws: Never.self) { try off.validate(content: #"{"other":1}"#, finishReason: "stop") }
        #expect(throws: Never.self) { try off.validate(content: #"{"id":true}"#, finishReason: "stop") }
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: #"{"other":1}"#, finishReason: "stop") }
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: #"{"id":true}"#, finishReason: "stop") }
        #expect(throws: Never.self) { try on.validate(content: #"{"id":"a"}"#, finishReason: "stop") }
        #expect(throws: Never.self) { try on.validate(content: #"{"id":3}"#, finishReason: "stop") }
    }

    @Test func policyPassesTheOptInThroughToTheQwenConstraint() throws {
        let schema = #"""
            {"type":"object","properties":{"age":{"type":"integer","minimum":0}},
             "required":["age"],"additionalProperties":false}
            """#
        let request = try F.request(format: F.schemaFormat(schema))
        let handle = TokenizerHandle(QwenByteTestTokenizer())
        let prompt = QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false))
        func constraint(validatesWidened: Bool) throws -> JSONAnswerConstraint {
            try #require(JSONAnswerPolicy.constraint(
                request: request, tokenizer: handle, modelID: request.model, modelType: "qwen3_5",
                defaultMaxTokens: 100, stopTokenIDs: F.stops, promptTokens: prompt,
                servesDistributedPair: false, families: .all, widensSchemas: true,
                validatesWidened: validatesWidened))
        }
        let on = try constraint(validatesWidened: true)
        let off = try constraint(validatesWidened: false)
        #expect(throws: Never.self) {
            try off.format.validate(content: #"{"age":-5}"#, finishReason: "stop")
        }
        #expect(throws: MLXOpenAIServiceError.self) {
            try on.format.validate(content: #"{"age":-5}"#, finishReason: "stop")
        }
        #expect(throws: Never.self) {
            try on.format.validate(content: #"{"age":1}"#, finishReason: "stop")
        }
    }

    @Test func exactSchemaKeepsItsCheckRegardlessOfTheFlag() throws {
        let schema = #"{"type":"object","properties":{"name":{"type":"string"}},"required":["name"],"additionalProperties":false}"#
        for validates in [false, true] {
            let exact = try #require(try format(schema, validatesWidened: validates))
            #expect(exact.checksOutput && exact.schema != nil)
            #expect(throws: MLXOpenAIServiceError.self) {
                try exact.validate(content: "not json", finishReason: "stop")
            }
            #expect(throws: Never.self) {
                try exact.validate(content: #"{"name":"x"}"#, finishReason: "stop")
            }
        }
    }

    @Test func defaultNilValidationIsProcessOnForQwenOnly() throws {
        let schema = #"""
            {"type":"object","properties":{"age":{"type":"integer","minimum":0}},
             "required":["age"],"additionalProperties":false}
            """#
        let responseFormat = try #require(try F.request(format: F.schemaFormat(schema)).responseFormat)
        let qwenOn = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: F.profile, widens: true, inProcessValidatesWidened: true))
        #expect(qwenOn.format.validatesWidened)
        let qwenOff = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: F.profile, widens: true, inProcessValidatesWidened: false))
        #expect(!qwenOff.format.validatesWidened)
        let gptOn = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: .gptOSSFinal, widens: true, inProcessValidatesWidened: true))
        #expect(!gptOn.format.validatesWidened)
        let gptOff = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: .gptOSSFinal, widens: true, inProcessValidatesWidened: false))
        #expect(!gptOff.format.validatesWidened)
        let production = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: F.profile, widens: true))
        #expect(production.format.validatesWidened == QwenJSONSchemaRewrite.validatesWidenedInProcess)
        let productionGPT = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: .gptOSSFinal, widens: true))
        #expect(!productionGPT.format.validatesWidened)
    }

    @Test func widenedFormatAndNonLiteralPatternFollowTheirOwnSwitches() throws {
        let schema = #"""
            {"type":"object","properties":{
              "contact":{"type":"string","format":"email"},
              "code":{"type":"string","pattern":"^[a-z]+[0-9]+$"}},
             "required":["contact","code"],"additionalProperties":false}
            """#
        let responseFormat = try #require(try F.request(format: F.schemaFormat(schema)).responseFormat)
        let widened = try #require(QwenJSONSchemaRewrite.answerFormat(
            responseFormat, profile: F.profile, widens: true, validatesWidened: true))
        #expect(widened.widening == .relaxed)
        let on = widened.format
        let off = try #require(try format(schema, validatesWidened: false))
        let valid = #"{"contact":"a@b.co","code":"abc12"}"#
        let badFormat = #"{"contact":"nope","code":"abc12"}"#
        let badPattern = #"{"contact":"a@b.co","code":"ABC!"}"#

        ToolConstraintValidation.$checksFormats.withValue(false) {
            JSPatternRegex.$override.withValue(false) {
                #expect(throws: Never.self) { try on.validate(content: valid, finishReason: "stop") }
                // Both switches default off: format and a non-literal pattern stay undecided.
                #expect(throws: Never.self) { try on.validate(content: badFormat, finishReason: "stop") }
                #expect(throws: Never.self) { try on.validate(content: badPattern, finishReason: "stop") }
            }
            JSPatternRegex.$override.withValue(true) {
                #expect(throws: Never.self) { try on.validate(content: badFormat, finishReason: "stop") }
                #expect(throws: MLXOpenAIServiceError.self) {
                    try on.validate(content: badPattern, finishReason: "stop")
                }
            }
        }
        ToolConstraintValidation.$checksFormats.withValue(true) {
            JSPatternRegex.$override.withValue(false) {
                #expect(throws: MLXOpenAIServiceError.self) {
                    try on.validate(content: badFormat, finishReason: "stop")
                }
                #expect(throws: Never.self) { try on.validate(content: badPattern, finishReason: "stop") }
            }
            JSPatternRegex.$override.withValue(true) {
                #expect(throws: MLXOpenAIServiceError.self) {
                    try on.validate(content: badFormat, finishReason: "stop")
                }
                #expect(throws: MLXOpenAIServiceError.self) {
                    try on.validate(content: badPattern, finishReason: "stop")
                }
                #expect(throws: Never.self) { try on.validate(content: valid, finishReason: "stop") }
                #expect(throws: Never.self) { try off.validate(content: badFormat, finishReason: "stop") }
                #expect(throws: Never.self) { try off.validate(content: badPattern, finishReason: "stop") }
            }
        }
    }

    @Test func rewrittenPydanticSchemaHoldsAgainstTheCallerSchema() throws {
        let off = try #require(try format(QwenJSONSchemaRewriteTests.pydantic, validatesWidened: false))
        let on = try #require(try format(QwenJSONSchemaRewriteTests.pydantic, validatesWidened: true))
        let valid = #"{"address":{"city":"B","street":"C"},"name":"S","nickname":null,"status":"new"}"#
        let invalidStatus = #"{"address":{"city":"B","street":"C"},"name":"S","nickname":null,"status":"oops"}"#
        let invalidNickname = #"{"address":{"city":"B","street":"C"},"name":"S","nickname":7,"status":"new"}"#
        #expect(throws: Never.self) { try off.validate(content: invalidStatus, finishReason: "stop") }
        #expect(throws: Never.self) { try on.validate(content: valid, finishReason: "stop") }
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: invalidStatus, finishReason: "stop") }
        #expect(throws: MLXOpenAIServiceError.self) { try on.validate(content: invalidNickname, finishReason: "stop") }
    }
}
