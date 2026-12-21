// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// A compiled JSON `response_format` for a constrained answer: the content
/// grammar plus a second check of the completed content. Exact Flint and
/// constrained Qwen share it; they differ only in the markup the answer may
/// never contain and the family named in content-free messages.
struct JSONAnswerFormat: Sendable {
    let grammar: FlintJSONGrammar
    /// `nil` for `json_object`, whose root must be an object.
    let schema: ToolValueSchema?
    /// The caller's schema when this format was widened from one
    /// (`QwenJSONSchemaRewrite`); nil for a format compiled from a schema.
    private(set) var originalSchema: MLXLMCommon.JSONValue? = nil
    let family: String
    /// False for a format widened from the request's (`QwenJSONSchemaRewrite`):
    /// best effort, so nothing is checked after generation and nothing refused
    /// unless `validatesWidened` is opted in.
    private(set) var checksOutput = true
    /// Opt-in post-validation of a widened format against `originalSchema`
    /// (`DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED`).
    private(set) var validatesWidened = false

    /// Compiles a format whose `requiresJSONOutput` is true: `json_object`, or
    /// a `json_schema` within the shared fail-closed subset.
    init(_ format: OpenAIResponseFormat, forbidding markup: [[UInt8]], family: String,
         propertyNames: ToolConstraintSchemaCompiler.PropertyNames = .response) throws {
        self.family = family
        guard format.type == .jsonSchema else {
            grammar = try FlintJSONGrammar(schema: nil, forbidding: markup, family: family)
            schema = nil
            return
        }
        guard let payload = format.jsonSchema else {
            throw ToolConstraintSchemaError.invalid("json_schema requires a json_schema payload")
        }
        let compiled = try ToolConstraintSchemaCompiler.compileResponseSchema(payload.schema, propertyNames: propertyNames)
        grammar = try FlintJSONGrammar(schema: compiled, forbidding: markup, family: family)
        schema = compiled
    }

    /// A forced call's arguments: one JSON object of the function's compiled
    /// parameters, never spelling the family's markup.
    init(arguments tool: CompiledToolSchema, profile: JSONAnswerProfile) throws {
        grammar = try FlintJSONGrammar(schema: tool.parameters, forbidding: profile.contentMarkers,
            family: profile.family)
        schema = tool.parameters
        family = profile.family
    }

    /// Defense in depth after constrained decoding. A failure, including a
    /// budget that ended before the value completed, is a typed 422 and never
    /// a successful completion. Messages never quote generated content.
    func validate(content: String, finishReason: String) throws {
        guard checksOutput || (validatesWidened && originalSchema != nil) else { return }
        let value = try decodedValue(content, finishReason: finishReason)
        if checksOutput {
            if let schema {
                guard ToolConstraintValidation.satisfies(value, schema: schema) else {
                    throw failure("content does not satisfy the json_schema")
                }
                return
            }
            guard case .object = value else {
                throw failure("json_object content must be a JSON object")
            }
            return
        }
        if let originalSchema {
            guard ToolConstraintValidation.satisfies(value, jsonSchema: originalSchema) else {
                throw failure("content does not satisfy the json_schema")
            }
        }
    }

    private func decodedValue(_ content: String, finishReason: String) throws -> MLXLMCommon.JSONValue {
        let truncated = finishReason == "length"
        // Generated JSON is read only as deep as a request body may nest.
        let data = Data(content.utf8)
        guard !JSONNestingLimit.refuses(data),
              let value = try? JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: data) else {
            throw failure(truncated
                ? "output budget ended before the JSON value was complete"
                : "content is not a single JSON value")
        }
        if truncated {
            // A root number is not self-delimiting: a truncated one still parses.
            switch value {
            case .int, .double:
                throw failure("output budget ended before the JSON value was complete")
            default:
                break
            }
        }
        return value
    }

    /// This format without the check after generation.
    func unchecked() -> JSONAnswerFormat {
        var format = self
        format.checksOutput = false
        return format
    }

    /// Retain the caller's schema for opt-in widened-answer validation.
    func retainingOriginalSchema(_ schema: MLXLMCommon.JSONValue) -> JSONAnswerFormat {
        var format = self
        format.originalSchema = schema
        return format
    }

    /// Validate a widened answer against `originalSchema` when enabled.
    func validatingWidened(_ enabled: Bool) -> JSONAnswerFormat {
        var format = self
        format.validatesWidened = enabled
        return format
    }

    private func failure(_ message: String) -> MLXOpenAIServiceError {
        .invalidResponseFormatOutput("\(family) \(message)")
    }
}

/// Visible content of one constrained JSON response, retained only until the
/// engine finishes so it can be validated. Never logged or sent to telemetry.
struct JSONAnswerOutput {
    private let format: JSONAnswerFormat
    private var content = ""

    init(_ format: JSONAnswerFormat) { self.format = format }

    mutating func observe(_ event: MLXServerGenerationEvent) {
        switch event {
        case .content(let text): content += text
        case .parsed(let parsed): content += parsed.content
        case .toolCall, .toolCallDelta, .logprobs, .info: break
        }
    }

    func validate(finishReason: String) throws {
        try format.validate(content: content, finishReason: finishReason)
    }
}
