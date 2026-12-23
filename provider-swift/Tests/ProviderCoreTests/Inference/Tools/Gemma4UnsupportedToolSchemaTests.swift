// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Prints the user's text and Gemma 4's served tool declarations; a message
/// that reads "unrenderable" fails as the template's own message checks do.
private struct GemmaToolTemplateTokenizer: MLXLMCommon.Tokenizer {
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.unicodeScalars.map { Int($0.value) } }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        String(String.UnicodeScalarView(tokenIds.compactMap(Unicode.Scalar.init)))
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        let text = messages.compactMap { $0["content"] as? String }.joined()
        if text == "unrenderable" { throw JinjaError.runtime("message has no text") }
        if text == "cancelled" { throw CancellationError() }
        return encode(text: text + (try ToolCallFuzzFixtures.renderGemmaTools(tools ?? [])), addSpecialTokens: false)
    }
}

/// A Gemma 4 request whose tool schemas the template cannot print is refused as
/// one, on the wire and on the local API; every other failure keeps its error.
@Suite("Gemma 4 unsupported tool schema", .serialized)
struct Gemma4UnsupportedToolSchemaTests {
    private static let padding = "[" + Array(repeating: "{}", count: ToolSchemaNormalization.maxNormalizedNodes)
        .joined(separator: ",") + "]"
    private static let malformedItems = #"{"type":"array","items":{"type":[42,"string"]}}"#

    /// One tool, past the work bound or within it, with `property` beside it.
    private static func body(_ property: String, oversized: Bool, text: String = "hi") -> Data {
        let pad = oversized ? #""pad":{"type":"string","anyOf":\#(padding)},"# : ""
        return Data((#"{"model":"gemma-4-26b-qat-4bit","messages":[{"role":"user","content":"\#(text)"}],"tools":[{"type":"function","#
            + #""function":{"name":"f","description":"d","parameters":{"type":"object","properties":{\#(pad)"p":\#(property)}}}}]}"#).utf8)
    }

    private static func render(_ body: Data, modelType: String = "gemma4_text") throws -> [Int] {
        try ProviderPromptContractPipeline.tokenizeProviderBody(body, tokenizer: GemmaToolTemplateTokenizer(), modelType: modelType)
    }

    @Test func theSwitchDefaultsOnAndReachesTheLaunchdJob() {
        #expect(Gemma4UnsupportedToolSchema.environmentKey == "DARKBLOOM_GEMMA_TOOL_SCHEMA_REFUSAL")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Gemma4UnsupportedToolSchema.environmentKey))
        if ProcessInfo.processInfo.environment[Gemma4UnsupportedToolSchema.environmentKey] == nil {
            #expect(Gemma4UnsupportedToolSchema.enabled)
        }
    }

    @Test(arguments: ["gemma4", "gemma4_text"])
    func anOversizedMalformedSchemaIsNamed(modelType: String) throws {
        let body = Self.body(Self.malformedItems, oversized: true)
        #expect(throws: Gemma4UnsupportedToolSchema()) { try Self.render(body, modelType: modelType) }
        try Gemma4UnsupportedToolSchema.$enabled.withValue(false) {
            let error = try #require(throws: (any Error).self) { try Self.render(body, modelType: modelType) }
            #expect(classifyInferenceErrorReason(error) == .jinjaTemplate && !(error is Gemma4UnsupportedToolSchema))
            let failure = ProviderLoop.sanitizedInferenceFailure(from: error, phase: .streamStart,
                errorReason: classifyInferenceErrorReason(error))
            #expect(failure == InferenceFailure(code: .templateRender, statusCode: 500, errorReason: .jinjaTemplate))
        }
    }

    /// Size alone refuses nothing, and a small malformed schema is repaired.
    @Test func whatStillRendersIsServed() throws {
        #expect(try !Self.render(Self.body(#"{"type":"integer"}"#, oversized: true)).isEmpty)
        #expect(try !Self.render(Self.body(Self.malformedItems, oversized: false)).isEmpty)
    }

    /// The same tools beside a cause of its own: the message, a cancellation.
    @Test func anotherCauseKeepsItsError() throws {
        let message = try #require(throws: (any Error).self) {
            try Self.render(Self.body(Self.malformedItems, oversized: true, text: "unrenderable"))
        }
        guard case JinjaError.runtime("message has no text") = message else { Issue.record("\(message)"); return }
        #expect(throws: CancellationError.self) {
            try Self.render(Self.body(Self.malformedItems, oversized: true, text: "cancelled"))
        }
        let other = JinjaError.runtime("upper filter requires string")
        for modelType in ["qwen3_5", "gpt_oss", "diffusion_gemma", nil] {
            let kept = Gemma4UnsupportedToolSchema.explaining(other, tools: [["function": ["name": "f"] as [String: any Sendable]]],
                modelType: modelType) { _ in Issue.record("rendered again for \(modelType ?? "nil")") }
            #expect(!(kept is Gemma4UnsupportedToolSchema))
        }
        #expect(!(Gemma4UnsupportedToolSchema.explaining(other, tools: nil, modelType: "gemma4") { _ in }
            is Gemma4UnsupportedToolSchema))
    }

    /// The frame keeps the code and reason a coordinator already refuses once
    /// with a 422, and names the schema beside them.
    @Test(arguments: [true, false])
    func theFrameNamesTheSchema(architecture: Bool) throws {
        try ProviderStreamErrorArchitecture.$override.withValue(architecture) {
            let error = Gemma4UnsupportedToolSchema()
            for reason in [classifyInferenceErrorReason(error), nil] {
                let failure = ProviderLoop.sanitizedInferenceFailure(from: error, phase: .streamStart, errorReason: reason)
                #expect(failure == InferenceFailure(code: .templateRender, statusCode: 422, errorReason: .jinjaTemplate,
                                                    refusal: .invalidToolSchema))
                let data = try ProviderProtocolCodec.encodeProviderMessage(.inferenceError(.init(requestId: "r", failure: failure)))
                let frame = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(frame["failure_code"] as? String == "template_render")
                #expect(frame["error_reason"] as? String == "jinja_template")
                #expect(frame["refusal_reason"] as? String == "invalid_tool_schema")
            }
        }
    }
}
