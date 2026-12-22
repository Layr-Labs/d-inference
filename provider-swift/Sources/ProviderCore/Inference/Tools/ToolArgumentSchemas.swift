// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// The tool declarations a call's arguments are read with
/// (`ToolChoicePromptPolicy.Prepared.argumentTools`): the caller's own
/// parameters, as sent, rather than the render types the ingress repair
/// (`ToolSchemaNormalization`) wrote for the chat template. The repair gives
/// every node one `type`, so a union, `not` or `if`/`then`/`else` node reads as
/// its first or default member, and the parser converted text to a type the
/// caller never declared (`"2.5"` stayed text under `oneOf: [integer, number]`
/// read as `integer`). The template still renders the repaired declarations.
///
/// A typeless `enum` or `const` node gets the JSON types of its values as its
/// `type`: it accepts exactly the instances the node accepts already, and lets
/// the parser read `"2"` as `2` under `enum: [1, 2]` as it did under the
/// repair's inferred type. A node the repair marked as a boolean schema it
/// rendered as a string (`ToolSchemaNormalization.originalBooleanSchemaKey`,
/// as the coordinator forwards `{}`, `true` and `false`) reads as that schema
/// again: `true` as `{}` with its annotations, `false` as `false`, as the
/// strict check (`ToolConstraintValidation`) already reads the marker.
enum ToolArgumentSchemas {
    /// The repair's own depth bound (`maxToolSchemaDepth` on the coordinator).
    static let maximumDepth = 64

    /// `rendered` with each tool's parameters replaced by its declaration in
    /// `declared` (by name), typed by `typingFiniteValues`. Nil when either is
    /// unknown, so the parser keeps reading `rendered`. A rendered tool with
    /// no declaration keeps its rendered parameters.
    static func reading(rendered: [OpenAITool]?, declared: [OpenAITool]?) -> [OpenAITool]? {
        guard let rendered, let declared else { return nil }
        let byName = Dictionary(declared.map { ($0.function.name, $0) }, uniquingKeysWith: { first, _ in first })
        return rendered.map { tool in
            guard let declaration = byName[tool.function.name] else { return tool }
            var copy = tool
            copy.function.parameters = declaration.function.parameters.map { typingFiniteValues($0, depth: 0) }
            return copy
        }
    }

    private static let schemaMapKeywords = [
        "properties", "patternProperties", "$defs", "definitions", "dependentSchemas",
    ]
    private static let schemaKeywords = [
        "items", "additionalItems", "additionalProperties", "contains", "propertyNames", "not",
        "if", "then", "else", "unevaluatedItems", "unevaluatedProperties",
    ]
    private static let schemaListKeywords = ["anyOf", "oneOf", "allOf", "prefixItems", "items"]

    /// `node` with every typeless `enum`/`const` schema typed by its values.
    /// Only schema positions are walked, never `enum`, `const`, `default` or
    /// `examples` values; past `maximumDepth` the node is returned as written.
    static func typingFiniteValues(_ node: MLXLMCommon.JSONValue, depth: Int) -> MLXLMCommon.JSONValue {
        guard depth < maximumDepth, case .object(var object) = node else { return node }
        if let original = originalBooleanSchema(object) { return original }
        for key in schemaMapKeywords {
            if case .object(let map)? = object[key] {
                object[key] = .object(map.mapValues { typingFiniteValues($0, depth: depth + 1) })
            }
        }
        for key in schemaKeywords {
            if let child = object[key], case .object = child {
                object[key] = typingFiniteValues(child, depth: depth + 1)
            }
        }
        for key in schemaListKeywords {
            if case .array(let members)? = object[key] {
                object[key] = .array(members.map { typingFiniteValues($0, depth: depth + 1) })
            }
        }
        if object["type"] == nil, let type = finiteValueType(object) {
            object["type"] = type
        }
        return .object(object)
    }

    /// Keywords that annotate and assert nothing (the strict check's
    /// `renderOnlyAnnotationKeys`); a marked node keeps them.
    private static let annotationKeywords: Set<String> = [
        "$anchor", "$comment", "$id", "$schema", "default", "deprecated", "description", "examples", "readOnly",
        "title", "writeOnly",
    ]

    /// The boolean schema a marked node stands for, read as the strict check
    /// reads it: a string `type`, a Boolean marker and annotations only. `true`
    /// is `{}` with the node's annotations, `false` is `false`. Nil for any
    /// other node, which is read as written.
    private static func originalBooleanSchema(_ object: [String: MLXLMCommon.JSONValue]) -> MLXLMCommon.JSONValue? {
        let marker = ToolSchemaNormalization.originalBooleanSchemaKey
        guard object["type"] == .string("string"), case .bool(let accepts)? = object[marker],
              object.keys.allSatisfy({ $0 == "type" || $0 == marker || annotationKeywords.contains($0) })
        else { return nil }
        guard accepts else { return .bool(false) }
        return .object(object.filter { annotationKeywords.contains($0.key) })
    }

    private static let typeOrder = ["null", "boolean", "integer", "number", "string", "array", "object"]

    /// The `type` naming exactly the JSON types of a node's `const`, or of its
    /// non-empty `enum`; nil when it declares neither.
    private static func finiteValueType(_ object: [String: MLXLMCommon.JSONValue]) -> MLXLMCommon.JSONValue? {
        let values: [MLXLMCommon.JSONValue]
        if let constant = object["const"] {
            values = [constant]
        } else if case .array(let members)? = object["enum"], !members.isEmpty {
            values = members
        } else {
            return nil
        }
        var names = Set(values.map(typeName))
        // `number` admits every integer.
        if names.contains("number") { names.remove("integer") }
        let ordered = typeOrder.filter(names.contains)
        return ordered.count == 1 ? .string(ordered[0]) : .array(ordered.map { .string($0) })
    }

    private static func typeName(_ value: MLXLMCommon.JSONValue) -> String {
        switch value {
        case .null: "null"
        case .bool: "boolean"
        case .int: "integer"
        case .double: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}

/// `DARKBLOOM_TOOL_ARGUMENT_NULLS`: the call parser's tool declarations keep a
/// JSON `null` as null.
///
/// `OpenAITool.toolSpec()` writes a JSON `null` inside a schema (`enum: [null]`,
/// `const: null`) as a value of a private type that the SDK's argument reader
/// (`JSONValue.from`) does not know, so it reads that value as a string. A
/// parameter that admits only null (`{"enum": [null]}`, typed `null` by
/// `ToolArgumentSchemas.typingFiniteValues`) then looks like a string schema
/// to the reader, which keeps the model's `null` as the text "null": a call
/// that breaks the caller's schema. With the switch on, `parserSpecs` writes
/// null as `NSNull`, which the reader reads as null. A parameter whose schema
/// lists the string "null" as an `enum` or `const` value keeps `toolSpec()`'s
/// form (`readerParameters`): a Qwen XML call writes that string and JSON null
/// alike, and the reader keeps the string, as without the switch. Set, `1`, `on`, `true` or
/// `yes` (trimmed, any letter case) turns it on for every model and any other
/// value turns it off for every model. Unset (or blank), it is on only for
/// Qwen 3.6 and Qwen 3.5 35B, the models an A/B measured it on, and Qwen 3.5
/// 9B, whose Qwen XML calls keep the same null as text (`defaultOnModelIDs`),
/// and off for every other model. Read once per process.
enum ToolArgumentNulls {
    static let environmentKey = "DARKBLOOM_TOOL_ARGUMENT_NULLS"
    /// The models whose call parser keeps null as null while the switch is unset,
    /// lowercase (`isOn` lowercases the id, so 'Qwen3.5-9B' matches "qwen3.5-9b").
    static let defaultOnModelIDs: Set<String> = [
        "qwen3.6-35b-a3b", "qwen3.6-35b-a3b-vl-mtp-mxfp8", "qwen3.5-35b-a3b", "qwen3.5-9b",
    ]
    /// The switch's set value; `nil` when it is unset or blank.
    static let configured = setting(ProcessInfo.processInfo.environment[environmentKey])
    /// The switch where the model is not known: its set value, else off.
    static let enabled = configured ?? false

    static func setting(_ raw: String?) -> Bool? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return InklingAutoCallRetry.isEnabled(raw)
    }

    /// The switch for a request to `model`: its set value for every model;
    /// unset, on only for `defaultOnModelIDs`.
    static func isOn(forModel model: String?, configured: Bool? = ToolArgumentNulls.configured) -> Bool {
        configured ?? model.map { defaultOnModelIDs.contains($0.lowercased()) } ?? false
    }
}

extension ToolArgumentSchemas {
    /// The tool declarations the call parser reads arguments with: each tool's
    /// `toolSpec()`, with its parameters' JSON nulls written as `NSNull` when
    /// `nulls` is on (`ToolArgumentNulls`); exactly `toolSpec()` when it is off.
    static func parserSpecs(_ tools: [OpenAITool]?, nulls: Bool = ToolArgumentNulls.enabled) -> [ToolSpec]? {
        guard let tools else { return nil }
        return tools.map { tool in
            var spec = tool.toolSpec()
            guard nulls, let parameters = tool.function.parameters,
                  var function = spec["function"] as? [String: any Sendable]
            else { return spec }
            function["parameters"] = readerParameters(parameters, written: function["parameters"])
            spec["function"] = function
            return spec
        }
    }

    /// `parameters` with JSON nulls as `NSNull`, except a parameter whose
    /// schema lists the string "null" (`listsNullString`): it keeps
    /// `toolSpec()`'s `written` form, so a call's `null` there stays the
    /// string, while every other parameter, null-only ones included, reads
    /// null as null. Where the listing is reached through a `$ref`, or the
    /// root is not an object of `properties`, the whole tool keeps `written`.
    static func readerParameters(_ parameters: MLXLMCommon.JSONValue, written: (any Sendable)?) -> any Sendable {
        let converted = readerValue(parameters)
        guard listsNullString(parameters) else { return converted }
        guard case .object(let root) = parameters, case .object(let properties)? = root["properties"],
              !["anyOf", "oneOf", "allOf", "$ref"].contains(where: { root[$0] != nil }),
              !listsNullString(.object(root.filter { $0.key != "properties" })),
              properties.values.allSatisfy({ !listsNullString($0) || !refersElsewhere($0) }),
              var reader = converted as? [String: any Sendable], let written = written as? [String: any Sendable],
              var readerProperties = reader["properties"] as? [String: any Sendable],
              let writtenProperties = written["properties"] as? [String: any Sendable]
        else { return written ?? converted }
        for (name, schema) in properties where listsNullString(schema) { readerProperties[name] = writtenProperties[name] }
        reader["properties"] = readerProperties
        return reader
    }

    /// Whether `value` has a `$ref` anywhere (a key so named counts too).
    private static func refersElsewhere(_ value: MLXLMCommon.JSONValue, depth: Int = 0) -> Bool {
        guard depth < maximumDepth else { return true }
        switch value {
        case .object(let object): return object["$ref"] != nil || object.values.contains { refersElsewhere($0, depth: depth + 1) }
        case .array(let members): return members.contains { refersElsewhere($0, depth: depth + 1) }
        default: return false
        }
    }

    /// Whether `value` lists the string "null" as an `enum` or `const` value
    /// anywhere. There the text `null` of a Qwen XML call can mean that
    /// string; with the schema's JSON null written as `NSNull` the reader,
    /// which prefers a literal the schema admits, would read it as null.
    static func listsNullString(_ value: MLXLMCommon.JSONValue, depth: Int = 0) -> Bool {
        guard depth < maximumDepth else { return false }
        switch value {
        case .object(let object):
            if object["const"] == .string("null") { return true }
            if case .array(let members)? = object["enum"], members.contains(.string("null")) { return true }
            return object.values.contains { listsNullString($0, depth: depth + 1) }
        case .array(let members):
            return members.contains { listsNullString($0, depth: depth + 1) }
        default:
            return false
        }
    }

    /// `value` as the SDK's argument reader takes a schema value, with `null`
    /// as `NSNull`; every other value as `toolSpec()` writes it. This is the
    /// SDK's own conversion (`JSONValue.sendableValue`, internal to
    /// MLXLMCommon); `toolSpec()`'s private copy differs only at `null`.
    /// Remove it, and the switch, once the SDK's `toolSpec()` writes `NSNull`.
    static func readerValue(_ value: MLXLMCommon.JSONValue) -> any Sendable {
        switch value {
        case .null: NSNull()
        case .bool(let bool): bool
        case .int(let int): int
        case .double(let double): double
        case .string(let string): string
        case .array(let members): members.map(readerValue)
        case .object(let object): object.mapValues(readerValue)
        }
    }
}

extension ToolChoicePromptPolicy.Prepared {
    /// The prepared request with the caller's declarations as sent
    /// (`declaredTools`), which `auto` calls are validated against, and the
    /// parser's reading of them (`argumentTools`). GLM renders and reads its
    /// declarations as sent already.
    func withDeclaredTools(_ declared: [OpenAITool]?, modelType: String?) -> Self {
        var copy = self
        copy.declaredTools = declared
        if !GLM5NextPromptPolicy.applies(modelType: modelType) {
            copy.argumentTools = ToolArgumentSchemas.reading(rendered: tools, declared: declared)
        }
        return copy
    }
}
