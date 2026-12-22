// Copyright © 2026 Eigen Labs.
//
// The declared tools of one request as the Qwen 3.5 XML call grammar sees
// them (`QwenStrictToolConstraint`). Arguments travel as
// `<parameter=NAME>\nVALUE\n</parameter>`, and the call parser
// (`Qwen35ToolCallParser`) keeps a value as text or converts it to one JSON
// type by the parameter's rendered schema. A parameter is constrained only
// when that conversion and the caller's schema agree on the type, so every
// value the grammar admits parses to an argument the schema accepts. Anything
// else (a keyword the subset cannot hold exactly, a union of several types,
// a cyclic `$ref`) leaves the request unconstrained, as before; a `lenient`
// family instead holds such a tool's names and each parameter that compiles
// (without the assertions the subset cannot spell), leaving those assertions
// and any parameter that still does not compile to the model.

import Foundation
import MLXLMCommon
import MLXLMServer

private typealias StrictJSON = MLXLMCommon.JSONValue

struct QwenStrictToolSchema: Sendable {
    enum Value: Sendable {
        /// Free text up to its close (`</parameter>`, or with
        /// `QwenXMLValueClose` one before `<parameter=` or `</function>`:
        /// `QwenValueCloseWatch`); the parser keeps it as a string.
        case text
        /// One of these texts, each followed by the value's closing framing
        /// (`QwenStrictToolSchema.valueClose`).
        case choice([[UInt8]])
        /// A string of a spelled `format` (`ToolStringFormat`), or an
        /// integer's digits within its bounds, then the value's closing
        /// framing; past `ToolStringFormatAutomaton.closingLength` bytes only
        /// a shortest way to its end.
        case format(ToolStringFormatAutomaton)
        /// One JSON value of the parameter's schema; the parser converts the
        /// text to that JSON type.
        case json(FlintJSONGrammar)
    }

    struct Parameter: Sendable {
        let name: [UInt8]
        let value: Value
    }

    struct Tool: Sendable {
        let name: [UInt8]
        /// Declared parameters, by name. A call never names another.
        let parameters: [Parameter]
        let required: FlintJSONPropertySet
        /// The declaration compiled as sent, not parameter by parameter
        /// (`lenient`), and the parser keeps every text parameter as text.
        let heldAsDeclared: Bool
    }

    /// Closes a choice or JSON value: the template's line break before the
    /// closing tag and after it.
    static let valueClose = Array("\n</parameter>\n".utf8)

    let tools: [Tool]

    /// The tools held to their whole declaration (`Tool.heldAsDeclared`).
    var toolsHeldAsDeclared: Set<String> {
        Set(tools.lazy.filter(\.heldAsDeclared).map { String(decoding: $0.name, as: UTF8.self) })
    }

    /// `declared`: the caller's declarations as sent, which `strict` calls are
    /// validated against. `rendered`: the same tools as the call parser reads
    /// them (`Prepared.argumentTools`, else after ingress normalization).
    /// `markers`: spellings no
    /// value may contain. `lenient` (every `auto` call of a family whose calls
    /// are returned as generated): a tool whose schema the subset cannot hold
    /// still has its name, its parameter names and its required parameters
    /// held, and each parameter that compiles alone follows its schema; any
    /// other value is free text up to `</parameter>`, which the parser reads as
    /// it does without a grammar.
    init(declared: [OpenAITool], rendered: [OpenAITool], forbidding markers: [[UInt8]], family: String,
         lenient: Bool = false, nullableChoiceParserNulls: Bool? = nil) throws {
        guard !declared.isEmpty, declared.count <= ToolConstraintSchemaCompiler.maxTools else {
            throw ToolConstraintSchemaError.unsupported("strict tool grammars need 1...\(ToolConstraintSchemaCompiler.maxTools) tools")
        }
        var names = Set<String>()
        var budget = Self.maximumInlinedNodes
        var tools: [Tool] = []
        for tool in declared {
            let name = tool.function.name
            guard tool.type == "function", ToolChoicePromptPolicy.isValidFunctionName(name), names.insert(name).inserted,
                  let parsed = rendered.first(where: { $0.function.name == name }) else {
                throw ToolConstraintSchemaError.unsupported("tool declarations differ from the rendered tools")
            }
            if lenient, Self.isOpenWithoutProperties(tool.function.parameters) {
                throw ToolConstraintSchemaError.unsupported("\(name) takes keys it does not declare")
            }
            let parsedProperties: [String: StrictJSON]
            if case .object(let object)? = parsed.function.parameters, case .object(let map)? = object["properties"] {
                parsedProperties = map
            } else {
                parsedProperties = [:]
            }
            // Nil skips the optional grammar probe. Both true and false use the
            // same declaration bridge as the serving handler for this request.
            lazy var parsedSpec = nullableChoiceParserNulls.flatMap {
                ToolArgumentSchemas.parserSpecs([parsed], nulls: $0)?.first
            }
            var parameters: [Parameter] = []
            var required = FlintJSONPropertySet()
            var heldAsDeclared = true
            do {
                let root = try Self.compileRoot(tool.function.parameters, budget: &budget)
                guard case .object(let properties, _, _) = root else {
                    throw ToolConstraintSchemaError.unsupported("\(name).parameters must be an object")
                }
                for (index, property) in properties.enumerated() {
                    let conversion = Self.parserConversion(parsedProperties[property.name])
                    let value = try Self.value(property.schema, conversion: conversion, forbidding: markers,
                                               family: family, parsesNull: {
                        guard nullableChoiceParserNulls != nil, tool.function.strict == true,
                              Self.declaresNullAlternative(tool.function.parameters, property: property.name),
                              let parsedSpec
                        else { return false }
                        let frame = "<tool_call>\n<function=\(name)>\n<parameter=\(property.name)>\nnull\n</parameter>\n</function>\n</tool_call>"
                        let parser = Qwen35ToolCallParser(startTag: "<tool_call>", endTag: "</tool_call>")
                        return parser.parse(content: frame, tools: [parsedSpec])?.function.arguments[property.name] == .null
                    })
                    parameters.append(Parameter(name: Array(property.name.utf8), value: value))
                    if property.required { required.insert(index) }
                    if conversion.literalSchema != nil { heldAsDeclared = false }
                }
            } catch where lenient {
                (parameters, required) = try Self.lenientParameters(tool.function.parameters, parsed: parsedProperties,
                    forbidding: markers, family: family, budget: &budget)
                heldAsDeclared = false
            }
            tools.append(Tool(name: Array(name.utf8), parameters: parameters, required: required,
                              heldAsDeclared: heldAsDeclared))
        }
        self.tools = tools
    }

    // MARK: - Compiling one tool

    /// A tool's parameters one at a time (`lenient`): each declared name, its
    /// schema where that parameter compiles alone beside the root's `$defs`
    /// (as written, else `relaxed`), else widened node by node where the
    /// parser reads it as JSON (`widened`), else free text; the root's
    /// `required` names. Names the call framing cannot carry, or a root that
    /// is not an object schema, still decline.
    private static func lenientParameters(
        _ raw: StrictJSON?, parsed: [String: StrictJSON], forbidding markers: [[UInt8]], family: String,
        budget: inout Int
    ) throws -> ([Parameter], FlintJSONPropertySet) {
        guard case .object(let root)? = raw, root["type"] == nil || root["type"] == .string("object") else {
            throw ToolConstraintSchemaError.unsupported("parameters must be an object schema")
        }
        guard case .object(let properties)? = root["properties"] else { return ([], FlintJSONPropertySet()) }
        guard properties.count <= FlintJSONPropertySet.capacity else {
            throw ToolConstraintSchemaError.unsupported("more parameters than a call can track")
        }
        var requiredNames = Set<String>()
        if case .array(let names)? = root["required"] {
            for case .string(let name) in names { requiredNames.insert(name) }
        }
        var parameters: [Parameter] = []
        var required = FlintJSONPropertySet()
        let definitions = FlintJSONGrammar.Widening.definitions(of: root)
        for (name, schema) in properties.sorted(by: { $0.key < $1.key }) {
            guard !name.isEmpty, !name.utf8.contains(62), !name.utf8.contains(10) else {
                throw ToolConstraintSchemaError.unsupported("a parameter name the call framing cannot carry")
            }
            var alone = root
            alone["properties"] = .object([name: schema])
            alone["required"] = .array([.string(name)])
            alone.removeValue(forKey: "additionalProperties")
            var value = Value.text
            for candidate in [StrictJSON.object(alone)] + relaxed(alone) {
                if case .object(let compiled, _, _)? = try? compileRoot(candidate, budget: &budget),
                   let property = compiled.first,
                   let held = try? Self.value(property.schema, conversion: parserConversion(parsed[name]),
                                              forbidding: markers, family: family) {
                    value = held
                    break
                }
            }
            if case .text = value, let held = widened(schema, definitions: definitions,
                                                      conversion: parserConversion(parsed[name]),
                                                      forbidding: markers, family: family) {
                value = held
            }
            if requiredNames.contains(name) { required.insert(parameters.count) }
            parameters.append(Parameter(name: Array(name.utf8), value: value))
        }
        return (parameters, required)
    }

    /// A parameter the subset cannot hold even relaxed, widened node by node
    /// (`FlintJSONGrammar.Shape`): only the nodes it cannot spell admit more,
    /// the rest keeps its type, keys, required keys and enums. Only where the
    /// parser reads the parameter as JSON of one type (`parserConversion`):
    /// the root is held to that type (and `null` where the parser reads it),
    /// and a parameter the parser keeps as text stays free text. Nil when
    /// the schema has nothing of that type, or outgrows the grammar.
    static func widened(_ schema: MLXLMCommon.JSONValue, definitions: [String: MLXLMCommon.JSONValue],
                        conversion: ParserConversion,
                        forbidding markers: [[UInt8]], family: String) -> Value? {
        typealias Shape = FlintJSONGrammar.Shape
        var widening = FlintJSONGrammar.Widening(definitions: definitions)
        let shape = widening.shape(schema)
        let members: [Shape]
        if case .union(let union) = shape { members = union } else { members = [shape] }
        let any = shape.isAny
        let held: Shape?
        switch conversion.kind {
        case .text:
            return nil
        case .object:
            held = any ? .openObject : members.first {
                if case .object = $0 { return true }
                if case .openObject = $0 { return true }
                return false
            }
        case .array:
            held = any ? .array(items: .any, minItems: 0, maxItems: nil)
                : members.first { if case .array = $0 { true } else { false } }
        case .integer:
            held = any || members.contains { if case .integer = $0 { true } else if case .number = $0 { true } else { false } }
                ? .integer : nil
        case .number:
            held = any ? .number : members.first {
                if case .integer = $0 { return true }
                if case .number = $0 { return true }
                return false
            }
        case .boolean:
            held = any ? .booleans([false, true]) : members.first { if case .booleans = $0 { true } else { false } }
        case .null:
            held = .null
        }
        guard let held else { return nil }
        let nullable = conversion.acceptsNull && (any || members.contains(where: \.isNull))
        let root = nullable ? FlintJSONGrammar.union([held, .null]) : held
        guard let grammar = try? FlintJSONGrammar(shape: root, forbidding: markers, family: family) else { return nil }
        return .json(grammar)
    }

    /// A root that declares no `properties` and does not close itself
    /// (`{"type": "object"}`, a kwargs tool), as it reaches the Mac: the
    /// grammar admits only declared keys, so such a tool could take no argument
    /// at all. A lenient family leaves that request unconstrained. An empty
    /// `properties`, and an empty `parameters` (`{}`, as `compileRoot` reads
    /// it), are a tool that takes no arguments. The coordinator's render repair
    /// writes `"properties": {}` into an open object root, so through it such a
    /// tool arrives, and is held, as taking no arguments.
    private static func isOpenWithoutProperties(_ raw: StrictJSON?) -> Bool {
        guard case .object(let root)? = raw, !root.isEmpty, root["properties"] == nil else { return false }
        return root["additionalProperties"] != .bool(false)
    }

    /// One parameter's schema without the value assertions the subset cannot
    /// spell (`minimum`, `format`, …) and without the ingress render repair
    /// beside a nullable union, as GPT-OSS's widened arguments read it: the
    /// value keeps its type, structure and enums, and the dropped assertion is
    /// left to the model, as without a grammar. Empty when the rewrite refuses
    /// or a node would not state what it accepts.
    private static func relaxed(_ alone: [String: StrictJSON]) -> [StrictJSON] {
        let unrepaired = GPTOSSAutoToolGrammar.withoutUnionRepair(.object(alone), depth: 0, unwraps: 0)
        guard let rewritten = ResponseSchemaRewrite.subset(unrepaired, relaxingAssertions: true),
              (try? ToolConstraintSchemaCompiler.requireExplicitResponseTypes(rewritten, path: "parameters")) != nil
        else { return [] }
        return [rewritten]
    }

    /// Check the original property before union folding drops render-only sibling types.
    /// Only a direct union with a separate null branch was qualified on real weights.
    private static func declaresNullAlternative(_ raw: StrictJSON?, property: String) -> Bool {
        guard let node = raw?.objectValue?["properties"]?.objectValue?[property]?.objectValue else { return false }
        let assertions = node.filter { !annotationKeywords.contains($0.key) }
        guard assertions.count == 1, let (keyword, branches) = assertions.first,
              keyword == "anyOf" || keyword == "oneOf", case .array(let members) = branches,
              members.count == 2 else { return false }
        return members.contains { $0.objectValue?.filter { !annotationKeywords.contains($0.key) }
            == ["type": .string("null")] }
    }

    /// The parameters schema with local `$ref`s inlined and the shapes the
    /// subset can hold exactly rewritten into it, compiled. A missing or empty
    /// schema takes no arguments.
    private static func compileRoot(_ raw: StrictJSON?, budget: inout Int) throws -> ToolValueSchema {
        guard let raw, raw != .object([:]) else {
            return .object(properties: [], allowsAdditional: false, nullable: false)
        }
        guard case .object(var root) = try clean(inlineReferences(raw, budget: &budget), depth: 0) else {
            throw ToolConstraintSchemaError.unsupported("parameters must be a schema object")
        }
        // No undeclared argument is ever generated, so a schema-valued
        // `additionalProperties` at the root only widens what is accepted.
        if let extra = root["additionalProperties"], extra != .bool(true), extra != .bool(false) {
            root.removeValue(forKey: "additionalProperties")
        }
        if root["type"] == nil { root["type"] = .string("object") }
        return try ToolConstraintSchemaCompiler.compileResponseSchema(.object(root), propertyNames: .identifiers)
    }

    static func containsFramingMarker(_ bytes: [UInt8], forbidding markers: [[UInt8]]) -> Bool {
        (markers + [QwenStrictToolBoundary.parameterClose]).contains { marker in
            bytes.count >= marker.count && (0...(bytes.count - marker.count)).contains { start in
                bytes[start..<(start + marker.count)].elementsEqual(marker)
            }
        }
    }

    /// What the grammar admits for one parameter. The caller's schema and the
    /// parser's reading must name the same type; nullability the parser cannot
    /// read back is dropped, as are choices whose text would not survive its
    /// framing.
    private static func value(_ schema: ToolValueSchema, conversion: ParserConversion,
                              forbidding markers: [[UInt8]], family: String, parsesNull: () -> Bool = { false }) throws -> Value {
        let null = conversion.acceptsNull && conversion.kind != .text
        let json: ToolValueSchema
        switch (schema, conversion.kind) {
        case (.string(let values, let nullable), .text):
            guard let values else { return .text }
            var spellings = Set(values.compactMap { value -> [UInt8]? in
                let bytes = Array(value.utf8)
                // The parser drops one framing line break on each side; a value
                // ending in CR would lose it as part of CRLF.
                guard bytes.last != 13, !containsFramingMarker(bytes, forbidding: markers) else { return nil }
                return bytes + valueClose
            })
            // The compiler carries JSON null separately from the finite strings.
            // Offer its spelling only when this parser returns the typed null.
            if nullable, parsesNull(), conversion.literal("null") == .null {
                spellings.insert(Array("null".utf8) + valueClose)
            }
            guard !spellings.isEmpty else {
                throw ToolConstraintSchemaError.unsupported("no enum value survives the call framing")
            }
            return .choice(spellings.sorted { $0.lexicographicallyPrecedes($1) })
        case (.formatted(let format, _), .text):
            // No spelling holds `<` or a line break (`ToolStringFormatTests`), so
            // none spells a marker or ends early. As for `.text`, the parser keeps
            // the text unless it spells a literal the rendered schema admits.
            return .format(format.automaton)
        case (.boundedInteger(let minimum, let maximum, let nullable), .integer),
             (.boundedInteger(let minimum, let maximum, let nullable), .number):
            // Its digits as written; JSON's `null` beside them where admitted.
            return .format(ToolStringFormatAutomaton.integers(minimum: minimum, maximum: maximum,
                                                              orNull: nullable && null))
        case (.integer(let values, let nullable), .integer), (.integer(let values, let nullable), .number):
            json = .integer(values: values, nullable: nullable && null)
        case (.number(nil, let nullable), .number):
            json = .number(values: nil, nullable: nullable && null)
        case (.number(nil, let nullable), .integer):
            // The parser reads only integral text here; every integer is a number.
            json = .integer(values: nil, nullable: nullable && null)
        case (.boolean(let values, let nullable), .boolean):
            json = .boolean(values: values, nullable: nullable && null)
        case (.object(let properties, let additional, let nullable), .object):
            json = .object(properties: properties, allowsAdditional: additional, nullable: nullable && null)
        case (.array(let items, let minItems, let maxItems, let nullable), .array):
            json = .array(items: items, minItems: minItems, maxItems: maxItems, nullable: nullable && null)
        case (.null, _) where null:
            json = .null
        default:
            throw ToolConstraintSchemaError.unsupported("a parameter the call parser reads as another type")
        }
        return .json(try FlintJSONGrammar(schema: json, forbidding: markers, family: family))
    }

    // MARK: - The parser's reading of a parameter

    /// How `Qwen35ToolCallParser` reads one parameter's text: a mirror of the
    /// SDK's `ToolArgumentNormalization.normalize` for a top-level string,
    /// over the rendered schema (`QwenStrictToolGrammarTests` checks it against
    /// the parser itself). It reads no `$ref`, where the parser follows a local
    /// one: such a parameter reads as text here, so one whose target is not a
    /// string stays unconstrained (`value`). The streamed call exposes a
    /// parameter as text exactly when the parser keeps its text, so streaming
    /// needs no reading of its own.
    struct ParserConversion: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case text, integer, number, boolean, object, array, null }
        let kind: Kind
        /// `null` (also `none`, `nil`) is read as JSON null.
        let acceptsNull: Bool
        /// For a `.text` reading: the schema under which some texts read as
        /// JSON literals (`QwenParserLiteralReading`), else nil. The grammar
        /// still holds such a parameter as text: the parser returns only a
        /// literal the declaration admits (`null` for an optional string), so
        /// every text the grammar admits still parses to a valid argument.
        var literalSchema: [String: MLXLMCommon.JSONValue]? = nil

        /// The literal the parser reads `text` as, when it does not keep it.
        func literal(_ text: String) -> MLXLMCommon.JSONValue? {
            literalSchema.flatMap { QwenParserLiteralReading.literal(text, schema: $0) }
        }
    }

    static func parserConversion(_ schema: MLXLMCommon.JSONValue?) -> ParserConversion {
        var text = ParserConversion(kind: .text, acceptsNull: false)
        if case .object(let object)? = schema, QwenParserLiteralReading.admitsLiteralType(object) {
            text.literalSchema = object
        }
        guard case .object(let object)? = schema,
              object["type"] != .string("string") || QwenParserLiteralReading.rendersSiblingType(object),
              let types = declaredTypes(object, depth: 0) else { return text }
        var concrete = types.subtracting(["null"])
        if concrete.contains("number") { concrete.remove("integer") }
        guard !types.contains("string"), concrete.count <= 1 else { return text }
        let null = types.contains("null")
        switch concrete.first {
        case nil: return .init(kind: .null, acceptsNull: null)
        case "integer": return .init(kind: .integer, acceptsNull: null)
        case "number": return .init(kind: .number, acceptsNull: null)
        case "boolean": return .init(kind: .boolean, acceptsNull: null)
        case "object": return .init(kind: .object, acceptsNull: null)
        case "array": return .init(kind: .array, acceptsNull: null)
        default: return .init(kind: .text, acceptsNull: null)
        }
    }

    private static func declaredTypes(_ schema: [String: StrictJSON], depth: Int) -> Set<String>? {
        guard depth < 32, ["$ref", "$dynamicRef", "not", "if", "then", "else"].allSatisfy({ schema[$0] == nil }) else {
            return nil
        }
        var result: Set<String>?
        let hinted = QwenParserLiteralReading.rendersSiblingType(schema)
        if !hinted, let raw = schema["type"] {
            let names: [String]
            switch raw {
            case .string(let name):
                names = [name]
            case .array(let members):
                let strings = members.compactMap { member -> String? in
                    if case .string(let name) = member { return name }
                    return nil
                }
                names = strings.count == members.count ? strings : []
            default:
                names = []
            }
            let mapped = names.compactMap(canonicalType)
            guard !names.isEmpty, mapped.count == names.count else { return nil }
            var set = Set(mapped)
            if set.contains("number") { set.insert("integer") }
            if schema["nullable"] == .bool(true) { set.insert("null") }
            result = set
        }
        for key in ["anyOf", "oneOf", "allOf"] where schema[key] != nil {
            guard case .array(let rawBranches)? = schema[key], !rawBranches.isEmpty else { return nil }
            var types: [Set<String>] = []
            for branch in rawBranches {
                guard case .object(let object) = branch, let branchTypes = declaredTypes(object, depth: depth + 1) else {
                    return nil
                }
                types.append(branchTypes)
            }
            let combined = types.dropFirst().reduce(types[0]) {
                key == "allOf" ? $0.intersection($1) : $0.union($1)
            }
            result = result.map { $0.intersection(combined) } ?? combined
        }
        if hinted, schema["nullable"] != .bool(true) { result?.remove("null") }
        return result
    }

    private static func canonicalType(_ name: String) -> String? { QwenParserLiteralReading.canonicalType(name) }

    // MARK: - `$ref`

    /// Keywords whose values are schemas, maps of schemas or lists of schemas.
    private static let schemaKeywords: Set<String> = [
        "items", "additionalProperties", "additionalItems", "not", "if", "then", "else", "contains",
        "propertyNames", "unevaluatedItems", "unevaluatedProperties", "contentSchema",
    ]
    private static let schemaMapKeywords: Set<String> = [
        "properties", "patternProperties", "dependentSchemas", "$defs", "definitions",
    ]
    private static let schemaListKeywords: Set<String> = ["anyOf", "oneOf", "allOf", "prefixItems"]
    /// Keywords no validator asserts.
    private static let annotationKeywords: Set<String> = [
        "description", "title", "default", "examples", "deprecated", "readOnly", "writeOnly", "$comment", "$id",
        "$schema", "$anchor", "format", "contentMediaType", "contentEncoding",
    ]
    /// Schema nodes per request, after inlining: references expand copies, so
    /// a deep diamond of them is refused instead of grown.
    static let maximumInlinedNodes = 20_000
    /// Deepest schema level of the inlined result, the root at 0. Each nested
    /// schema and each reference followed is one level, so references that
    /// compose deep targets are refused while they expand, before any
    /// later walk recurses over the result. A schema without references
    /// cannot reach it through ingress (`JSONNestingLimit`).
    static let maximumInlinedDepth = JSONNestingLimit.maximumDepth

    /// A slash remains a separator even when a combining mark follows it.
    /// Split before unescaping, including an empty final property name.
    static func inklingPointerParts(_ pointer: String) -> [Substring]? {
        guard pointer.utf8.count <= 1024, pointer.utf8.starts(with: "#/".utf8),
              !pointer.utf8.contains(0x25) else { return nil }
        return pointer.utf8.dropFirst(2).split(separator: 0x2F, omittingEmptySubsequences: false)
            .map { Substring(String(decoding: $0, as: UTF8.self)) }
    }

    static func isInklingSchema(_ value: MLXLMCommon.JSONValue) -> Bool {
        switch value {
        case .object, .bool: return true
        default: return false
        }
    }

    /// Decode an original RFC 6901 token for both Inkling checks. A decoded
    /// tilde is data, so `~01` names `~1` and `~~01` is never valid.
    static func decodeInklingToken(_ token: Substring) -> String? {
        var scalars = token.unicodeScalars.makeIterator()
        var result = ""
        while let scalar = scalars.next() {
            if scalar != "~" {
                result.unicodeScalars.append(scalar)
                continue
            }
            guard let code = scalars.next() else { return nil }
            switch code {
            case "0": result.append("~")
            case "1": result.append("/")
            default: return nil
            }
        }
        return result
    }

    /// Replaces every local `$ref` (`#/...`, a JSON pointer into the tool's
    /// parameters) with a copy of its target, as the coordinator's resolver
    /// does for the builds it lists; the definitions themselves are dropped.
    /// Recursive references, references to other documents and references
    /// with asserting siblings are refused. The validator ignores the render
    /// type the normalizer writes beside a reference, so it is dropped too.
    static func inlineReferences(
        _ root: MLXLMCommon.JSONValue, budget: inout Int, simpleResourceOnly: Bool = false
    ) throws -> MLXLMCommon.JSONValue {
        var remaining = budget
        defer { budget = remaining }
        // The opt-in Inkling grammar handles one unambiguous resource only.
        // Fall back instead of interpreting a nested relative reference at the root.
        func checkResource(_ node: StrictJSON) throws {
            if simpleResourceOnly, case .object(let object) = node,
               object["$id"] != nil || object["id"] != nil || object["$dynamicRef"] != nil
                    || object["$recursiveRef"] != nil {
                throw ToolConstraintSchemaError.unsupported("scoped reference")
            }
        }
        func target(_ pointer: String) throws -> StrictJSON {
            guard pointer.utf8.count <= ToolSchemaNormalization.maxReferenceBytes else {
                throw ToolConstraintSchemaError.unsupported("local reference too long")
            }
            let parts: [Substring]
            if simpleResourceOnly {
                guard let tokens = inklingPointerParts(pointer), tokens.count <= 32 else {
                    throw ToolConstraintSchemaError.unsupported("invalid local reference")
                }
                parts = tokens
            } else {
                guard pointer.hasPrefix("#/"), !pointer.contains("%") else {
                    throw ToolConstraintSchemaError.unsupported("only local $ref pointers are resolved")
                }
                parts = pointer.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
            }
            var node = root
            for raw in parts {
                try checkResource(node)
                let token: String
                if simpleResourceOnly {
                    guard let decoded = decodeInklingToken(raw) else {
                        throw ToolConstraintSchemaError.unsupported("reference escape")
                    }
                    token = decoded
                } else {
                    token = raw.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                }
                switch node {
                case .object(let object):
                    guard let index = object.index(forKey: token),
                          !simpleResourceOnly || object[index].key.utf8.elementsEqual(token.utf8) else {
                        throw ToolConstraintSchemaError.unsupported("$ref target is missing")
                    }
                    node = object[index].value
                case .array(let items):
                    guard let index = Int(token), items.indices.contains(index),
                          !simpleResourceOnly || String(index) == token else {
                        throw ToolConstraintSchemaError.unsupported("$ref target is missing")
                    }
                    node = items[index]
                default:
                    throw ToolConstraintSchemaError.unsupported("$ref target is missing")
                }
            }
            if simpleResourceOnly, !isInklingSchema(node) {
                throw ToolConstraintSchemaError.unsupported("reference target is not a schema")
            }
            return node
        }
        // `depth` counts every nested schema and every reference followed,
        // checked before the node expands.
        func schema(_ node: StrictJSON, _ open: [String], depth: Int) throws -> StrictJSON {
            remaining -= 1
            try checkResource(node)
            guard remaining > 0, open.count <= 32, depth <= maximumInlinedDepth else {
                throw ToolConstraintSchemaError.unsupported("$ref expansion exceeds its bounds")
            }
            guard case .object(let object) = node else { return node }
            if let reference = object["$ref"] {
                guard case .string(let pointer) = reference, !open.contains(pointer),
                      object.keys.allSatisfy({ ["$ref", "type", "$defs", "definitions"].contains($0)
                          || annotationKeywords.contains($0) }) else {
                    throw ToolConstraintSchemaError.unsupported("recursive, non-local or constrained $ref")
                }
                return try schema(target(pointer), open + [pointer], depth: depth + 1)
            }
            func child(_ value: StrictJSON) throws -> StrictJSON { try schema(value, open, depth: depth + 1) }
            var result: [String: StrictJSON] = [:]
            for (key, value) in object {
                if key == "$defs" || key == "definitions" { continue }
                if schemaKeywords.contains(key) {
                    if case .array(let items) = value, key == "items" {
                        result[key] = .array(try items.map(child))
                    } else {
                        result[key] = try child(value)
                    }
                } else if schemaMapKeywords.contains(key), case .object(let map) = value {
                    result[key] = .object(try map.mapValues(child))
                } else if schemaListKeywords.contains(key), case .array(let items) = value {
                    result[key] = .array(try items.map(child))
                } else {
                    result[key] = value
                }
            }
            return .object(result)
        }
        return try schema(root, [], depth: 0)
    }

    // MARK: - Rewriting into the subset

    /// Drops annotations the subset compiler refuses and folds the unions it
    /// can hold exactly: one type and null (`anyOf`/`oneOf` of a schema and
    /// `{"type":"null"}`, Pydantic's `Optional`), a single `allOf` branch,
    /// and objects beside an open object (any object). The validator ignores
    /// the render type the normalizer writes beside a union, so it is dropped,
    /// as is the empty `properties` the render repair (the provider's and the
    /// coordinator's) writes there.
    static func clean(_ node: MLXLMCommon.JSONValue, depth: Int) throws -> MLXLMCommon.JSONValue {
        guard depth <= ToolConstraintSchemaCompiler.maxDepth * 2 else {
            throw ToolConstraintSchemaError.unsupported("schema nesting exceeds its bounds")
        }
        guard case .object(var object) = node else { return node }
        guard object[ToolSchemaNormalization.originalBooleanSchemaKey] == nil else {
            throw ToolConstraintSchemaError.unsupported("an allow-all schema")
        }
        // A format the grammar spells is held (`ToolConstraintSchemaCompiler.spellsFormats`).
        let spelled = ToolConstraintSchemaCompiler.spellsFormats
            && object["format"].map { if case .string(let name) = $0 { ToolStringFormat(rawValue: name) != nil } else { false } } == true
        for key in annotationKeywords where !["description", "title", "default", "examples", "deprecated",
                                              "readOnly", "writeOnly"].contains(key) && !(spelled && key == "format") {
            object.removeValue(forKey: key)
        }
        let unions = ["anyOf", "oneOf", "allOf"].filter { object[$0] != nil }
        if let union = unions.first {
            // The render repair's empty `properties` beside a union asserts nothing.
            if object["properties"] == .object([:]) { object.removeValue(forKey: "properties") }
            guard unions.count == 1, case .array(let rawBranches)? = object[union], !rawBranches.isEmpty,
                  object.keys.allSatisfy({ $0 == union || $0 == "type" || $0 == "nullable"
                      || annotationKeywords.contains($0) }) else {
                throw ToolConstraintSchemaError.unsupported("keywords beside a union")
            }
            let branches = try rawBranches.map { try clean($0, depth: depth + 1) }
            if union == "allOf" {
                // allOf is conjunctive with a sibling type, so they must agree.
                guard branches.count == 1, object["nullable"] == nil,
                      object["type"].map({ $0 == branches[0].objectValue?["type"] }) ?? true else {
                    throw ToolConstraintSchemaError.unsupported("allOf beyond one schema")
                }
                return branches[0]
            }
            return try fold(branches, exclusive: union == "oneOf")
        }
        if case .object(let properties)? = object["properties"] {
            object["properties"] = .object(try properties.mapValues { try clean($0, depth: depth + 1) })
        }
        if let items = object["items"] { object["items"] = try clean(items, depth: depth + 1) }
        return .object(object)
    }

    private static func fold(_ branches: [StrictJSON], exclusive: Bool) throws -> StrictJSON {
        let nulls = branches.filter(isNullOnly)
        let others = branches.filter { !isNullOnly($0) }
        guard others.count <= 1 || exclusive == false else {
            throw ToolConstraintSchemaError.unsupported("oneOf of several schemas")
        }
        var result: StrictJSON
        switch others.count {
        case 0:
            return .object(["type": .string("null")])
        case 1:
            result = others[0]
        default:
            // Objects beside an open object: the union is every object.
            guard let open = others.first(where: isOpenObject),
                  others.allSatisfy({ $0.objectValue?["type"] == .string("object") }) else {
                throw ToolConstraintSchemaError.unsupported("a union of several schemas")
            }
            result = open
        }
        guard !nulls.isEmpty else { return result }
        guard case .object(var object) = result else {
            throw ToolConstraintSchemaError.unsupported("a nullable union branch that is not a schema object")
        }
        // oneOf: null must match exactly one branch.
        if exclusive, admitsNull(object) {
            throw ToolConstraintSchemaError.unsupported("oneOf whose branches both admit null")
        }
        object["nullable"] = .bool(true)
        if case .array(var values)? = object["enum"], !values.contains(.null) {
            values.append(.null)
            object["enum"] = .array(values)
        }
        if let constant = object.removeValue(forKey: "const") {
            object["enum"] = .array(constant == .null ? [.null] : [constant, .null])
        }
        return .object(object)
    }

    private static func isNullOnly(_ schema: StrictJSON) -> Bool {
        guard case .object(let object) = schema else { return false }
        let assertions = object.filter { !annotationKeywords.contains($0.key) }
        return assertions == ["type": .string("null")] || assertions == ["enum": .array([.null])]
            || assertions == ["const": .null]
    }

    private static func isOpenObject(_ schema: StrictJSON) -> Bool {
        guard case .object(let object) = schema else { return false }
        let assertions = object.filter { !annotationKeywords.contains($0.key) }
        guard assertions["type"] == .string("object"), assertions["additionalProperties"].map({ $0 == .bool(true) }) ?? true
        else { return false }
        if case .object(let properties)? = assertions["properties"], !properties.isEmpty { return false }
        return assertions.keys.allSatisfy { ["type", "additionalProperties", "properties"].contains($0) }
    }

    private static func admitsNull(_ object: [String: StrictJSON]) -> Bool {
        if object["nullable"] == .bool(true) { return true }
        if case .array(let types)? = object["type"], types.contains(.string("null")) { return true }
        if case .array(let values)? = object["enum"], values.contains(.null) { return true }
        return object["const"] == .null
    }
}

private extension MLXLMCommon.JSONValue {
    var objectValue: [String: MLXLMCommon.JSONValue]? {
        if case .object(let object) = self { return object }
        return nil
    }
}
