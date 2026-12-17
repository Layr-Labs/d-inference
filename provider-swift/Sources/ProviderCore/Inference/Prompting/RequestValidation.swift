// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer

/// Request fields refused at the API, before acceptance (HTTP 400, F26): an
/// empty `messages`, a `temperature` outside OpenAI's `[0, 2]`, and a
/// `json_schema` response format whose schema is not a JSON Schema
/// (`isWellFormed`), each with its own refusal reason and fixed message. The
/// local chat API checks all three (`LocalChatUploadResponder`), the
/// coordinator handler the last two (`ProviderLoop.handleInferenceRequest`;
/// the coordinator refuses an empty conversation itself). A
/// `max_tokens` beyond the model's window is not refused: the engine clamps
/// it to what the window leaves (`EngineV2Bridge.outputTokens`).
///
/// `DARKBLOOM_STRICT_REQUEST_VALIDATION=0` (or `false`, `no`, `off`; read once
/// per process; forwarded by the LaunchAgent) serves such requests as before.
enum RequestValidation {
    static let environmentKey = "DARKBLOOM_STRICT_REQUEST_VALIDATION"
    static let enabledInProcess = enabled(in: ProcessInfo.processInfo.environment)
    static let temperatureRange: ClosedRange<Float> = 0...2

    static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var isEnabled: Bool { override ?? enabledInProcess }

    /// Why `request` is refused, or nil when it is served. `requiresMessages`:
    /// the local API; the coordinator already refuses a body without
    /// `messages` or `input` before it reaches a provider.
    static func refusal(for request: OpenAIChatCompletionRequest,
                        requiresMessages: Bool = true) -> InferenceRefusalReason? {
        guard isEnabled else { return nil }
        if requiresMessages, request.messages.isEmpty { return .emptyMessages }
        if let temperature = request.temperature, !(temperature.isFinite && temperatureRange.contains(temperature)) {
            return .samplingOutOfRange
        }
        if let format = request.responseFormat, format.type == .jsonSchema,
           let schema = format.jsonSchema?.schema, !isWellFormed(schema) {
            return .invalidResponseSchema
        }
        return nil
    }

    static let typeNames: Set<String> = ["null", "boolean", "object", "array", "number", "string", "integer"]
    private static let schemaKeywords = ["additionalProperties", "additionalItems", "not", "if", "then", "else",
                                         "contains", "propertyNames", "unevaluatedItems", "unevaluatedProperties"]
    private static let schemaMapKeywords = ["properties", "patternProperties", "$defs", "definitions",
                                            "dependentSchemas"]
    private static let countKeywords = ["minLength", "maxLength", "minItems", "maxItems", "minProperties",
                                        "maxProperties", "minContains", "maxContains"]
    private static let numberKeywords = ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"]

    /// Whether `schema` reads as a JSON Schema (draft 7 to 2020-12) by the
    /// shape of its keywords: a schema is a Boolean or an object; `type` names
    /// JSON types; subschemas, maps of them and lists of them are what they
    /// say; `required` lists strings; counts are non-negative integers,
    /// bounds numbers, `multipleOf` positive, `enum` a list, `pattern` a
    /// regular expression. Unknown keywords are annotations. A schema nested
    /// beyond 64 levels is refused.
    static func isWellFormed(_ schema: MLXLMCommon.JSONValue, depth: Int = 0) -> Bool {
        guard depth <= 64 else { return false }
        switch schema {
        case .bool: return true
        case .object(let node):
            if let type = node["type"] {
                switch type {
                case .string(let name): guard typeNames.contains(name) else { return false }
                case .array(let names):
                    guard !names.isEmpty else { return false }
                    var seen = Set<String>()
                    for name in names {
                        guard case .string(let text) = name, typeNames.contains(text), seen.insert(text).inserted
                        else { return false }
                    }
                default: return false
                }
            }
            for key in schemaKeywords {
                if let sub = node[key], !isWellFormed(sub, depth: depth + 1) { return false }
            }
            for key in schemaMapKeywords {
                guard let map = node[key] else { continue }
                guard case .object(let entries) = map,
                      entries.values.allSatisfy({ isWellFormed($0, depth: depth + 1) }) else { return false }
            }
            for key in ["anyOf", "oneOf", "allOf", "prefixItems"] {
                guard let list = node[key] else { continue }
                guard case .array(let branches) = list, !branches.isEmpty,
                      branches.allSatisfy({ isWellFormed($0, depth: depth + 1) }) else { return false }
            }
            switch node["items"] {
            case nil: break
            case .array(let tuple)?: guard tuple.allSatisfy({ isWellFormed($0, depth: depth + 1) }) else { return false }
            case let sub?: guard isWellFormed(sub, depth: depth + 1) else { return false }
            }
            if let required = node["required"] {
                guard case .array(let names) = required,
                      names.allSatisfy({ if case .string = $0 { true } else { false } }) else { return false }
            }
            if let values = node["enum"], case .array = values {} else if node["enum"] != nil { return false }
            for key in countKeywords {
                guard let value = node[key] else { continue }
                guard let count = integer(value), count >= 0 else { return false }
            }
            for key in numberKeywords {
                guard let value = node[key] else { continue }
                // Draft 4's Boolean `exclusiveMinimum`/`exclusiveMaximum`.
                if key.hasPrefix("exclusive"), case .bool = value { continue }
                guard number(value) != nil else { return false }
            }
            if let value = node["multipleOf"] {
                guard let step = number(value), step > 0 else { return false }
            }
            if let value = node["pattern"] {
                guard case .string(let pattern) = value, (try? NSRegularExpression(pattern: pattern)) != nil
                else { return false }
            }
            return true
        default:
            return false
        }
    }

    private static func integer(_ value: MLXLMCommon.JSONValue) -> Int? {
        switch value {
        case .int(let number): number
        case .double(let number) where number.rounded() == number && abs(number) < 1e15: Int(number)
        default: nil
        }
    }

    private static func number(_ value: MLXLMCommon.JSONValue) -> Double? {
        switch value {
        case .int(let number): Double(number)
        case .double(let number) where number.isFinite: number
        default: nil
        }
    }
}
