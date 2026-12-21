// Copyright © 2026 Eigen Labs.
//
// Fail-closed JSON-Schema subset used by forced tool-choice enforcement.
// Gemma consumes it in the sampler grammar; Qwen consumes it at the withheld
// parser/validation boundary before any call is exposed, or, to a client that
// streams, when each call's frame closes (`ToolStreamPreparation`).
// The subset is intentionally small and exact. Unsupported assertion keywords
// are rejected for required/named choices instead of being prompt-only theater.

import Foundation
import MLXLMCommon
import MLXLMServer

private typealias SchemaJSONValue = MLXLMCommon.JSONValue

enum ToolConstraintMode: Sendable, Equatable {
    case none
    case auto
    case required
    case named(String)

    var requiresInferenceConstraint: Bool {
        switch self {
        case .none, .required, .named: true
        case .auto: false
        }
    }

    var telemetryValue: String {
        switch self {
        case .none: "none"
        case .auto: "auto"
        case .required: "required"
        case .named: "named"
        }
    }
}

struct CompiledToolSchema: Sendable {
    let name: String
    let parameters: ToolValueSchema
}

indirect enum ToolValueSchema: Sendable {
    struct Property: Sendable {
        let name: String
        let schema: ToolValueSchema
        let required: Bool
    }

    case object(properties: [Property], allowsAdditional: Bool, nullable: Bool)
    case array(items: ToolValueSchema, minItems: Int, maxItems: Int?, nullable: Bool)
    case string(values: [String]?, nullable: Bool)
    /// Any string of `format`'s spelled language (`ToolStringFormat`); only
    /// compiled while `ToolConstraintSchemaCompiler.spellsFormats` is set.
    case formatted(ToolStringFormat, nullable: Bool)
    /// Any integer from `minimum` to `maximum` (nil: open); only compiled
    /// while `ToolConstraintSchemaCompiler.spellsFormats` is set.
    case boundedInteger(minimum: Int?, maximum: Int?, nullable: Bool)
    case boolean(values: [Bool]?, nullable: Bool)
    case integer(values: [Int]?, nullable: Bool)
    case number(values: [Double]?, nullable: Bool)
    case null

    var nullable: Bool {
        switch self {
        case .object(_, _, let nullable),
            .array(_, _, _, let nullable),
            .string(_, let nullable),
            .formatted(_, let nullable),
            .boundedInteger(_, _, let nullable),
            .boolean(_, let nullable),
            .integer(_, let nullable),
            .number(_, let nullable):
            nullable
        case .null:
            true
        }
    }
}

enum ToolConstraintSchemaError: LocalizedError, Equatable {
    case invalid(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let detail):
            "invalid tool constraint schema: \(detail)"
        case .unsupported(let detail):
            "unsupported tool constraint schema: \(detail)"
        }
    }
}

enum ToolConstraintSchemaCompiler {
    enum PropertyNames {
        case identifiers, json

        static let environmentKey = "DARKBLOOM_JSON_RESPONSE_PROPERTY_NAMES"
        static let response = PropertyNames(environmentValue: ProcessInfo.processInfo.environment[environmentKey])

        init(environmentValue: String?) {
            let value = environmentValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            self = environmentValue == nil || ["1", "on", "true", "yes"].contains(value) ? .json : .identifiers
        }

        var maxBytes: Int { self == .json ? 256 : 64 }
    }

    static let maxTools = 64
    static let maxProperties = 128
    static let maxDepth = 16
    static let maxArrayItems = 16
    static let maxGrammarComplexity = 50_000
    /// The most values an `enum` may list. Inkling 2's bounded integer ranges
    /// (`InklingAutoToolBounds`), held as choices, compile under a larger
    /// limit set only while that path compiles; the grammar's own complexity
    /// limit still bounds the whole list.
    static let maxEnumValues = 128
    @TaskLocal static var enumValuesLimit = maxEnumValues
    /// OpenRouter's tool-call validator reads Draft 7, where `nullable` is
    /// no keyword: `{"type":"string","nullable":true}` does not admit null.
    /// While this is set (`ToolCallSchemaGuard` compiles the Gemma 4 call
    /// grammar under it), `nullable` admits null only beside
    /// `nullUnionMarker`, which a union rewrite (`ResponseSchemaRewrite`)
    /// writes where the declaration itself admits null; a `type` list with
    /// `null` and a finite set holding null admit it as before.
    @TaskLocal static var draft7Nullable = false
    /// Internal: a rewritten `anyOf` of a schema and `{"type":"null"}`
    /// (`ResponseSchemaRewrite`). Never rendered; only ever compiled.
    static let nullUnionMarker = "x-db-null-union"
    /// Set while `ToolCallSchemaGuard`'s call grammars compile (Gemma 4's,
    /// the Qwen strict grammar): a string's `format` compiles to
    /// `ToolValueSchema.formatted` where the grammars spell it
    /// (`ToolStringFormat`), asserts nothing where OpenRouter's validator does
    /// not know it, and stays unsupported for `regex`; an integer's
    /// `minimum`, `maximum`, `exclusiveMinimum` and `exclusiveMaximum`
    /// compile to `ToolValueSchema.boundedInteger`. Each asserts nothing on
    /// another type, as in Draft 7. Unset, they are unsupported, as before.
    @TaskLocal static var spellsFormats = false
    /// Use the same integer DFA for complexity accounting and emission,
    /// including each intermediate compilation during widening.
    @TaskLocal static var gemmaIntegerCost = false

    static func compile(
        tools: [OpenAITool]?,
        mode: ToolConstraintMode
    ) throws -> [CompiledToolSchema] {
        let tools = tools ?? []
        guard tools.count <= maxTools else {
            throw ToolConstraintSchemaError.invalid("at most \(maxTools) tools are allowed")
        }
        if mode.requiresInferenceConstraint {
            switch mode {
            case .required, .named:
                guard !tools.isEmpty else {
                    throw ToolConstraintSchemaError.invalid(
                        "required tool_choice needs at least one declared function")
                }
            case .none, .auto:
                break
            }
        }

        var names = Set<String>()
        var compiled: [CompiledToolSchema] = []
        var grammarComplexity = 0
        compiled.reserveCapacity(tools.count)
        for tool in tools {
            guard tool.type == "function" else {
                throw ToolConstraintSchemaError.unsupported(
                    "only function tools can be inference-constrained")
            }
            let name = tool.function.name
            guard ToolChoicePromptPolicy.isValidFunctionName(name) else {
                throw ToolConstraintSchemaError.invalid(
                    "tool function names must match ^[a-zA-Z0-9_-]{1,64}$")
            }
            guard names.insert(name).inserted else {
                throw ToolConstraintSchemaError.invalid(
                    "tool function names must be unique")
            }
            let raw = tool.function.parameters ?? .object(["type": .string("object")])
            let schema = try compileSchema(
                raw, depth: 0, path: "\(name).parameters",
                allowRenderMetadata: mode.requiresInferenceConstraint)
            guard case .object = schema else {
                throw ToolConstraintSchemaError.invalid(
                    "\(name).parameters must have type object")
            }
            grammarComplexity += name.utf8.count + grammarCost(schema)
            guard grammarComplexity <= maxGrammarComplexity else {
                throw ToolConstraintSchemaError.unsupported(
                    "combined tool grammar exceeds the \(maxGrammarComplexity)-unit safety limit")
            }
            compiled.append(CompiledToolSchema(name: name, parameters: schema))
        }

        if case .named(let selected) = mode, !names.contains(selected) {
            throw ToolConstraintSchemaError.invalid(
                "tool_choice names an undeclared function")
        }
        return compiled
    }

    /// A response_format schema uses the same fail-closed subset at any root
    /// type. Without the normalizer's render metadata an allow-all `{}` stays
    /// unsupported instead of compiling to a forced argument's free string,
    /// and every node must declare what it accepts.
    static func compileResponseSchema(
        _ raw: MLXLMCommon.JSONValue, propertyNames: PropertyNames = .response
    ) throws -> ToolValueSchema {
        let schema = try compileSchema(
            raw, depth: 0, path: "json_schema.schema", allowRenderMetadata: false, propertyNames: propertyNames)
        guard grammarCost(schema) <= maxGrammarComplexity else {
            throw ToolConstraintSchemaError.unsupported(
                "json_schema grammar exceeds the \(maxGrammarComplexity)-unit safety limit")
        }
        try requireExplicitResponseTypes(raw, path: "json_schema.schema")
        return schema
    }

    /// The compiler infers `string` for an untyped leaf, which is the right
    /// render type for a tool argument but would silently narrow an untyped
    /// (accept-anything) output schema. Runs after compilation, which already
    /// bounded the depth and validated these subschema positions. GPT-OSS's
    /// widened `auto` arguments (`GPTOSSAutoToolGrammar.widenedArguments`)
    /// apply it, after compiling, to a rewritten declaration for the same
    /// reason.
    static func requireExplicitResponseTypes(_ raw: MLXLMCommon.JSONValue, path: String) throws {
        guard case .object(let object) = raw else { return }
        let typed = (object["type"].map { $0 != .null } ?? false)
            || ["properties", "additionalProperties", "items", "enum", "const"].contains { object[$0] != nil }
        guard typed else {
            throw ToolConstraintSchemaError.unsupported("\(path) has no type and would accept any JSON value")
        }
        if case .object(let properties)? = object["properties"] {
            for (name, child) in properties.sorted(by: { $0.key < $1.key }) {
                try requireExplicitResponseTypes(child, path: propertyPath(path, name))
            }
        }
        if let items = object["items"] { try requireExplicitResponseTypes(items, path: "\(path).items") }
    }

    /// Preserve identifier diagnostics; never place arbitrary response-key
    /// text (possibly multiline) in a diagnostic.
    private static func propertyPath(_ path: String, _ name: String) -> String {
        ToolChoicePromptPolicy.isValidFunctionName(name) ? "\(path).properties.\(name)" : "\(path).properties[]"
    }

    private static func grammarCost(_ schema: ToolValueSchema) -> Int {
        let nullableBranchCost: Int
        if case .null = schema {
            nullableBranchCost = 0
        } else {
            nullableBranchCost = schema.nullable ? 4 : 0
        }
        let baseCost = boundedGrammarAdd(
            8, nullableBranchCost)
        let payloadCost: Int
        switch schema {
        case .object(let properties, _, _):
            payloadCost = properties.reduce(2) {
                boundedGrammarAdd(
                    $0,
                    boundedGrammarAdd(
                        $1.name.utf8.reduce(2) { $0 + ($1 < 32 ? 6 : ($1 == 34 || $1 == 92 ? 2 : 1)) },
                        grammarCost($1.schema)))
            }
        case .array(let items, _, let maxItems, _):
            let count = maxItems ?? maxArrayItems
            payloadCost = boundedGrammarAdd(
                2,
                boundedGrammarMultiply(
                    boundedGrammarAdd(grammarCost(items), 1),
                    count))
        case .string(let values, _):
            payloadCost =
                values?.reduce(0) {
                    boundedGrammarAdd($0, $1.utf8.count + 10)
                } ?? 16
        case .formatted(let format, _):
            payloadCost = format.automaton.stateCount
        case .boundedInteger(let minimum, let maximum, _):
            let integers = gemmaIntegerCost
                ? ToolStringFormatAutomaton.gemmaIntegers(minimum: minimum, maximum: maximum)
                : ToolStringFormatAutomaton.integers(minimum: minimum, maximum: maximum)
            payloadCost = integers.stateCount
        case .boolean(let values, _):
            payloadCost = boundedGrammarMultiply(values?.count ?? 2, 5)
        case .integer(let values, _):
            payloadCost =
                values?.reduce(0) {
                    boundedGrammarAdd($0, String($1).count)
                } ?? 20
        case .number(let values, _):
            payloadCost =
                values?.reduce(0) {
                    boundedGrammarAdd($0, String($1).count)
                } ?? 40
        case .null:
            payloadCost = 4
        }
        return boundedGrammarAdd(baseCost, payloadCost)
    }

    private static func boundedGrammarAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? maxGrammarComplexity + 1 : min(maxGrammarComplexity + 1, sum)
    }

    private static func boundedGrammarMultiply(_ lhs: Int, _ rhs: Int) -> Int {
        let (product, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow
            ? maxGrammarComplexity + 1
            : min(maxGrammarComplexity + 1, product)
    }

    private static func compileSchema(
        _ raw: SchemaJSONValue,
        depth: Int,
        path: String,
        allowRenderMetadata: Bool,
        propertyNames: PropertyNames = .identifiers
    ) throws -> ToolValueSchema {
        guard depth <= maxDepth else {
            throw ToolConstraintSchemaError.unsupported(
                "\(path) exceeds maximum nesting depth \(maxDepth)")
        }
        guard case .object(let object) = raw else {
            throw ToolConstraintSchemaError.invalid("\(path) must be a schema object")
        }

        // Normalization rewrites the allow-all `{}` / `true` schemas into a
        // render-safe marker shape. In grammar modes (required/named) that
        // shape compiles to the free string the original `{}` compiled to
        // before normalization carried the marker. In auto mode the marker
        // stays unsupported so compilation falls back to raw validation,
        // which restores the exact allow-all semantics — a compiled string
        // grammar would wrongly reject schema-valid non-string values.
        // Annotations beside the marker (the coordinator keeps a `{}`'s
        // `description`) assert nothing and compile the same way.
        if let marker = object[ToolSchemaNormalization.originalBooleanSchemaKey] {
            guard allowRenderMetadata,
                marker == .bool(true),
                object["type"] == .string("string"),
                object.keys.allSatisfy({
                    $0 == "type" || $0 == ToolSchemaNormalization.originalBooleanSchemaKey
                        || ToolConstraintValidation.renderOnlyAnnotationKeys.contains($0)
                })
            else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) uses reserved schema metadata")
            }
            return .string(values: nil, nullable: false)
        }

        // A DIRECT (un-normalized) empty `{}` schema is the same allow-all
        // case: grammar modes keep compiling it as a free string, but auto
        // must fall back to raw validation instead of letting the inferred
        // string type reject schema-valid non-string values.
        if !allowRenderMetadata, object.isEmpty {
            throw ToolConstraintSchemaError.unsupported(
                "\(path) empty schemas accept any value")
        }

        var supported: Set<String> = [
            "type", "properties", "required", "additionalProperties", "items",
            "minItems", "maxItems", "nullable", "enum", "const", "description",
            "title", "default", "examples", "deprecated", "readOnly", "writeOnly",
            nullUnionMarker,
        ]
        if spellsFormats {
            if case .string? = object["format"] { supported.insert("format") }
            supported.formUnion(integerBoundKeywords)
        }
        if let keyword = object.keys.first(where: { !supported.contains($0) }) {
            throw ToolConstraintSchemaError.unsupported(
                "\(path) uses \(keyword)")
        }

        let declaredNullable = try bool(
            object["nullable"], default: false, path: "\(path).nullable")
        let nullUnion = try bool(
            object[nullUnionMarker], default: false, path: "\(path).\(nullUnionMarker)")
        let explicitNullable = draft7Nullable ? nullUnion : (declaredNullable || nullUnion)
        let (declaredKind, typeNullable) = try schemaType(
            object, path: "\(path).type")
        let enumValues = try finiteValues(object: object, path: path)
        // In grammar modes a typeless node whose enum/const holds null takes
        // the type the ingress repair would give it, behind its switch
        // (`TypelessNullToolSchemas`); otherwise it reads as a string.
        let typelessNullKind = allowRenderMetadata
            ? TypelessNullToolSchemas.kind(of: object, finiteValues: enumValues) : nil
        let kind = typelessNullKind ?? declaredKind
        var nullable = explicitNullable || typeNullable || typelessNullKind != nil
        // JSON Schema applies `type` and `enum`/`const` conjunctively: a
        // nullable type admits null only when the finite value set itself
        // contains null. Without this the grammar would build a null branch —
        // and the post-validator would accept null — for values the declared
        // enum excludes (e.g. `{"type":["string","null"],"enum":["ok"]}`).
        if let enumValues, !enumValues.contains(.null) {
            nullable = false
        }

        switch kind {
        case "object":
            return try compileObject(
                object, finiteValues: enumValues, nullable: nullable,
                depth: depth, path: path,
                allowRenderMetadata: allowRenderMetadata, propertyNames: propertyNames)
        case "array":
            guard enumValues == nil else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) uses enum/const on an array")
            }
            guard let items = object["items"] else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) array requires a single items schema")
            }
            let minItems = try nonnegativeInt(
                object["minItems"], default: 0, path: "\(path).minItems")
            let maxItems = try optionalNonnegativeInt(
                object["maxItems"], path: "\(path).maxItems")
            guard minItems <= maxArrayItems,
                maxItems.map({ $0 <= maxArrayItems && $0 >= minItems }) ?? true
            else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) array bounds must be within 0...\(maxArrayItems)")
            }
            return .array(
                items: try compileSchema(
                    items, depth: depth + 1, path: "\(path).items",
                    allowRenderMetadata: allowRenderMetadata, propertyNames: propertyNames),
                minItems: minItems,
                maxItems: maxItems,
                nullable: nullable)
        case "string":
            var format: ToolStringFormat?
            if spellsFormats, case .string(let name)? = object["format"] {
                format = try ToolStringFormat.spelled(name)
                try rejectKeywords(object, ["pattern", "minLength", "maxLength"], path: path)
            } else {
                try rejectKeywords(
                    object, ["pattern", "format", "minLength", "maxLength"],
                    path: path)
            }
            let values = try enumValues.map { values in
                try values.compactMap { value -> String? in
                    if value == .null, nullable { return nil }
                    guard case .string(let string) = value else {
                        throw ToolConstraintSchemaError.invalid(
                            "\(path) enum/const does not match type string")
                    }
                    return string
                }
            }
            if let format {
                guard let values else { return .formatted(format, nullable: nullable) }
                // Finite choices keep those OpenRouter's validator accepts.
                let valid = values.filter { CfworkerFormat.satisfied($0, format: format.rawValue) != false }
                guard !valid.isEmpty || nullable else {
                    throw ToolConstraintSchemaError.invalid("\(path) enum/const admits no \(format.rawValue) value")
                }
                return .string(values: valid, nullable: nullable)
            }
            return .string(values: values, nullable: nullable)
        case "boolean":
            let values = try enumValues.map { values in
                try values.compactMap { value -> Bool? in
                    if value == .null, nullable { return nil }
                    guard case .bool(let flag) = value else {
                        throw ToolConstraintSchemaError.invalid(
                            "\(path) enum/const does not match type boolean")
                    }
                    return flag
                }
            }
            return .boolean(values: values, nullable: nullable)
        case "integer":
            let bounds = spellsFormats ? try integerBounds(object, path: path) : nil
            if !spellsFormats { try rejectNumericAssertions(object, path: path) }
            let values = try enumValues.map { values in
                try values.compactMap { value -> Int? in
                    if value == .null, nullable { return nil }
                    let integer: Int?
                    switch value {
                    case .int(let value):
                        integer = value
                    case .double(let value)
                    where value.isFinite
                        && value.rounded() == value
                        && abs(value) < 9_007_199_254_740_992.0:
                        integer = Int(exactly: value)
                    default:
                        integer = nil
                    }
                    guard let integer else {
                        throw ToolConstraintSchemaError.invalid(
                            "\(path) enum/const does not match type integer")
                    }
                    return integer
                }
            }
            if let bounds {
                guard let values else {
                    return .boundedInteger(minimum: bounds.minimum, maximum: bounds.maximum, nullable: nullable)
                }
                let valid = values.filter { value in
                    (bounds.minimum.map { value >= $0 } ?? true) && (bounds.maximum.map { value <= $0 } ?? true)
                }
                guard !valid.isEmpty || nullable else {
                    throw ToolConstraintSchemaError.invalid("\(path) enum/const admits no value within its bounds")
                }
                return .integer(values: valid, nullable: nullable)
            }
            return .integer(values: values, nullable: nullable)
        case "number":
            try rejectNumericAssertions(object, path: path)
            guard enumValues == nil else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) uses enum/const on number; use integer or string for exact choices")
            }
            return .number(values: nil, nullable: nullable)
        case "null":
            guard enumValues == nil || enumValues == [.null] else {
                throw ToolConstraintSchemaError.invalid(
                    "\(path) enum/const does not match type null")
            }
            return .null
        default:
            throw ToolConstraintSchemaError.unsupported(
                "\(path) has unsupported type \(kind)")
        }
    }

    private static func compileObject(
        _ object: [String: SchemaJSONValue],
        finiteValues: [SchemaJSONValue]?,
        nullable: Bool,
        depth: Int,
        path: String,
        allowRenderMetadata: Bool,
        propertyNames: PropertyNames
    ) throws -> ToolValueSchema {
        guard finiteValues == nil else {
            throw ToolConstraintSchemaError.unsupported(
                "\(path) uses enum/const on an object")
        }
        let rawProperties: [String: SchemaJSONValue]
        if let value = object["properties"] {
            guard case .object(let properties) = value else {
                throw ToolConstraintSchemaError.invalid(
                    "\(path).properties must be an object")
            }
            rawProperties = properties
        } else {
            rawProperties = [:]
        }
        guard rawProperties.count <= maxProperties else {
            throw ToolConstraintSchemaError.invalid(
                "\(path) has more than \(maxProperties) properties")
        }
        if propertyNames == .json, !rawProperties.keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }) {
            throw ToolConstraintSchemaError.unsupported("response property names must be 1–256 UTF-8 bytes")
        }
        let required: Set<String>
        if let value = object["required"] {
            guard case .array(let values) = value else {
                throw ToolConstraintSchemaError.invalid(
                    "\(path).required must be an array")
            }
            var names = Set<String>()
            for value in values {
                guard case .string(let name) = value, propertyNames != .json || name.utf8.count <= propertyNames.maxBytes,
                      let index = rawProperties.index(forKey: name),
                      propertyNames != .json || rawProperties[index].key.utf8.elementsEqual(name.utf8) else {
                    throw ToolConstraintSchemaError.invalid(
                        "\(path).required contains an undeclared property")
                }
                guard names.insert(name).inserted else {
                    throw ToolConstraintSchemaError.invalid(
                        "\(path).required contains a duplicate property")
                }
            }
            required = names
        } else {
            required = []
        }

        let allowsAdditional: Bool
        if let additional = object["additionalProperties"] {
            guard case .bool(let flag) = additional else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path).additionalProperties must be boolean")
            }
            allowsAdditional = flag
        } else {
            allowsAdditional = true
        }

        var properties: [ToolValueSchema.Property] = []
        properties.reserveCapacity(rawProperties.count)
        for (name, raw) in rawProperties.sorted(by: { $0.key < $1.key }) {
            if propertyNames == .identifiers, !ToolChoicePromptPolicy.isValidFunctionName(name) {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) property names must match ^[a-zA-Z0-9_-]{1,64}$")
            }
            properties.append(.init(
                name: name,
                schema: try compileSchema(
                    raw, depth: depth + 1, path: propertyPath(path, name),
                    allowRenderMetadata: allowRenderMetadata, propertyNames: propertyNames),
                required: required.contains(name)))
        }
        return .object(
            properties: properties,
            allowsAdditional: allowsAdditional,
            nullable: nullable)
    }

    private static func schemaType(
        _ object: [String: SchemaJSONValue],
        path: String
    ) throws -> (String, Bool) {
        guard let value = object["type"], value != .null else {
            if object["properties"] != nil || object["additionalProperties"] != nil {
                return ("object", false)
            }
            if object["items"] != nil {
                return ("array", false)
            }
            return ("string", false)
        }
        if case .string(let type) = value { return (type.lowercased(), false) }
        if case .array(let members) = value {
            let types = try members.map { member -> String in
                guard case .string(let type) = member else {
                    throw ToolConstraintSchemaError.invalid("\(path) members must be strings")
                }
                return type.lowercased()
            }
            let nonNull = types.filter { $0 != "null" }
            guard types.contains("null"), nonNull.count == 1 else {
                throw ToolConstraintSchemaError.unsupported(
                    "\(path) supports only one type plus null")
            }
            return (nonNull[0], true)
        }
        throw ToolConstraintSchemaError.invalid("\(path) must be a string")
    }

    private static func finiteValues(
        object: [String: SchemaJSONValue],
        path: String
    ) throws -> [SchemaJSONValue]? {
        if let constant = object["const"] {
            guard object["enum"] == nil else {
                throw ToolConstraintSchemaError.invalid(
                    "\(path) cannot contain both const and enum")
            }
            return [constant]
        }
        guard let raw = object["enum"] else { return nil }
        guard case .array(let values) = raw, !values.isEmpty, values.count <= enumValuesLimit else {
            throw ToolConstraintSchemaError.invalid(
                "\(path).enum must contain 1...\(enumValuesLimit) values")
        }
        return values
    }

    private static func rejectKeywords(
        _ object: [String: SchemaJSONValue],
        _ keys: [String],
        path: String
    ) throws {
        if let key = keys.first(where: { object[$0] != nil }) {
            throw ToolConstraintSchemaError.unsupported("\(path) uses \(key)")
        }
    }

    private static let integerBoundKeywords: Set<String> = [
        "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
    ]

    /// An integer's bounds as the integers they admit, nil without any;
    /// `multipleOf` stays unsupported. Draft 7 reads `exclusiveMinimum` and
    /// `exclusiveMaximum` as numbers (Draft 4's booleans are unsupported).
    private static func integerBounds(
        _ object: [String: SchemaJSONValue],
        path: String
    ) throws -> (minimum: Int?, maximum: Int?)? {
        try rejectKeywords(object, ["multipleOf"], path: path)
        func number(_ key: String) throws -> Double? {
            switch object[key] {
            case nil: return nil
            case .int(let value)?: return Double(value)
            case .double(let value)? where value.isFinite: return value
            default: throw ToolConstraintSchemaError.unsupported("\(path).\(key) must be a number")
            }
        }
        let limit = Double(ToolStringFormatAutomaton.integerMagnitudeLimit)
        var lows: [Double] = []
        var highs: [Double] = []
        if let value = try number("minimum") { lows.append(value.rounded(.up)) }
        if let value = try number("exclusiveMinimum") { lows.append(value.rounded(.down) + 1) }
        if let value = try number("maximum") { highs.append(value.rounded(.down)) }
        if let value = try number("exclusiveMaximum") { highs.append(value.rounded(.up) - 1) }
        guard !lows.isEmpty || !highs.isEmpty else { return nil }
        let minimum = lows.max().map { Int(min(max($0, -limit), limit)) }
        let maximum = highs.min().map { Int(min(max($0, -limit), limit)) }
        if let minimum, let maximum, minimum > maximum {
            throw ToolConstraintSchemaError.invalid("\(path) bounds admit no integer")
        }
        return (minimum, maximum)
    }

    private static func rejectNumericAssertions(
        _ object: [String: SchemaJSONValue],
        path: String
    ) throws {
        try rejectKeywords(
            object,
            ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf"],
            path: path)
    }

    private static func bool(
        _ value: SchemaJSONValue?,
        default defaultValue: Bool,
        path: String
    ) throws -> Bool {
        guard let value else { return defaultValue }
        guard case .bool(let flag) = value else {
            throw ToolConstraintSchemaError.invalid("\(path) must be boolean")
        }
        return flag
    }

    private static func nonnegativeInt(
        _ value: SchemaJSONValue?,
        default defaultValue: Int,
        path: String
    ) throws -> Int {
        guard let value else { return defaultValue }
        let number: Int?
        switch value {
        case .int(let integer):
            number = integer
        case .double(let decimal) where decimal.isFinite:
            number = Int(exactly: decimal)
        default:
            number = nil
        }
        guard let number, number >= 0 else {
            throw ToolConstraintSchemaError.invalid("\(path) must be a nonnegative integer")
        }
        return number
    }

    private static func optionalNonnegativeInt(
        _ value: SchemaJSONValue?,
        path: String
    ) throws -> Int? {
        guard let value else { return nil }
        return try nonnegativeInt(value, default: 0, path: path)
    }
}
