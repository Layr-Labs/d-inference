// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Inkling auto calls with flat closed argument objects")
struct InklingFlatObjectCallTests {
    typealias Value = MLXLMCommon.JSONValue
    static let flat: [String: Value] = [
        "type": .string("object"), "properties": .object(["location": .object(["type": .string("string")])]),
        "required": .array([.string("location")]), "unevaluatedProperties": .bool(false),
    ]
    static let extra = ["location": Value.string("Paris"), "count": .int(1)]

    func validate(_ schema: [String: Value], arguments: [String: Value] = Self.extra,
                  checksEveryCall: Bool = true) throws {
        var prepared = try InklingAutoCallCheckTests.prepared(checked: true)
        var declared = try #require(prepared.tools)
        declared[0].function.parameters = .object(schema)
        prepared = prepared.withDeclaredTools(declared, modelType: InklingAutoCallCheckTests.inkling)
        // Every call checked, as the native Inkling `auto` path sets it, or no check at all.
        prepared.validatesAutoCallsBeforeStart = checksEveryCall
        prepared.checksEveryInklingCall = checksEveryCall
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", arguments)],
            prepared: prepared, responseStarted: true)
    }

    @Test func flatObjectRejectsOnlyUndeclaredArguments() throws {
        for dialect in [nil, "https://json-schema.org/draft/2020-12/schema",
                        "https://json-schema.org/draft/2019-09/schema"] {
            var schema = Self.flat
            schema["$schema"] = dialect.map(Value.string)
            schema["description"] = .string("A weather lookup")
            try validate(schema, arguments: ["location": .string("Paris")])
            #expect(throws: (any Error).self) { try validate(schema) }
        }
        let empty: [String: Value] = [
            "type": .string("object"), "properties": .object([:]), "unevaluatedProperties": .bool(false),
        ]
        try validate(empty, arguments: [:])
        #expect(throws: (any Error).self) { try validate(empty, arguments: ["count": .int(1)]) }
    }

    @Test func otherSourcesOfEvaluatedNamesAndOtherDialectsKeepTheirMeaning() throws {
        let count = Value.object(["properties": .object(["count": .object(["type": .string("integer")])])])
        let controls: [(String, Value)] = [
            ("additionalProperties", .bool(true)), ("additionalProperties", .object(["type": .string("integer")])),
            ("patternProperties", .object(["^c[a-z]+$": .bool(true)])),
            ("allOf", .array([count])), ("anyOf", .array([count])), ("oneOf", .array([count])),
            ("dependentSchemas", .object(["location": count])),
            ("$schema", .string("http://json-schema.org/draft-07/schema#")),
            ("$schema", .string("https://example.invalid/custom")),
            ("unevaluatedProperties", .bool(true)), ("unevaluatedProperties", .object(["type": .string("integer")])),
        ]
        for (key, value) in controls {
            var schema = Self.flat
            schema[key] = value
            try validate(schema)
        }
        var conditional = Self.flat
        conditional["if"] = .object(["required": .array([.string("location")])])
        conditional["then"] = count
        try validate(conditional)
        var reference = Self.flat
        reference["$defs"] = .object(["more": count])
        reference["$ref"] = .string("#/$defs/more")
        try validate(reference)
        var open = Self.flat
        open.removeValue(forKey: "unevaluatedProperties")
        try validate(open)
        try validate(Self.flat, checksEveryCall: false)
        var nested = Self.flat
        nested["properties"] = .object(["location": .object(Self.flat)])
        try validate(nested, arguments: ["location": .object(Self.extra)])
        var unicode = Self.flat
        unicode["properties"] = .object(["é": .object([:])])
        unicode.removeValue(forKey: "required")
        try validate(unicode, arguments: ["e\u{301}": .int(1)])
    }
}
