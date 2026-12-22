// Copyright © 2026 Eigen Labs.

import MLXLMCommon
import Testing

@testable import ProviderCore

@Suite("Inkling fixed-count ASCII argument patterns")
struct InklingArgumentPatternTests {
    typealias Value = MLXLMCommon.JSONValue

    private func rejects(_ value: String, _ pattern: String, name: String = "code",
                         declaredName: String = "code", root: [String: Value] = [:],
                         property: [String: Value] = [:]) -> Bool {
        var field = property
        field["pattern"] = .string(pattern)
        var schema = root
        schema["properties"] = .object([declaredName: .object(field)])
        return InklingArgumentPattern.rejects(InklingAutoCallCheckTests.call("get_weather", [name: .string(value)]),
            schema: .object(schema))
    }

    @Test func completedCallUsesReceivedDeclarationAndOperatorPolicy() throws {
        let pattern: Value = .object(["type": .string("object"), "properties": .object([
            "location": .object(["type": .string("string"), "pattern": .string("^[A-Z]{2}$")])
        ])])
        let invalid = InklingAutoCallCheckTests.call("get_weather", ["location": .string("Paris")])
        let valid = InklingAutoCallCheckTests.call("get_weather", ["location": .string("US")])
        // Every call checked, as the native Inkling `auto` path sets it.
        var prepared = try InklingAutoCallCheckTests.prepared(checked: true)
        prepared.checksEveryInklingCall = true
        var declared = try #require(prepared.tools)
        declared[0].function.parameters = pattern
        let original = prepared.withDeclaredTools(declared, modelType: InklingAutoCallCheckTests.inkling)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([invalid], prepared: original, responseStarted: true)
        }
        try ToolConstraintValidation.validate([valid], prepared: original, responseStarted: true)
        try ToolConstraintValidation.validate([invalid], prepared: prepared, responseStarted: true)
        var unchecked = original
        unchecked.validatesAutoCallsBeforeStart = false
        unchecked.checksEveryInklingCall = false
        try ToolConstraintValidation.validate([invalid], prepared: unchecked, responseStarted: true)
    }

    @Test func fixedWidthMatchesOnlyItsASCIIRange() {
        for code in ["US", "AZ", "ZA"] { #expect(!rejects(code, "^[A-Z]{2}$")) }
        for code in ["", "U", "Paris", "Us", "U0", "ＵＳ", "U\u{301}"] {
            #expect(rejects(code, "^[A-Z]{2}$"))
        }
        #expect(!rejects("US\n", "^[A-Z]{2}$"))
        #expect(!rejects("US\r\n", "^[A-Z]{2}$"))
        #expect(!rejects("US\u{2028}", "^[A-Z]{2}$"))
        #expect(!rejects("abc", "^[a-z]{3}$"))
        #expect(rejects("aBc", "^[a-z]{3}$"))
        #expect(!rejects("0", "^[0-9]{1}$"))
        #expect(rejects("７", "^[0-9]{1}$"))
        #expect(!rejects(String(repeating: "9", count: 128), "^[0-9]{128}$"))
        #expect(rejects(String(repeating: "9", count: 127), "^[0-9]{128}$"))
        #expect(rejects(String(repeating: "X", count: 16384), "^[A-Z]{2}$"))
        #expect(!rejects(String(repeating: "X", count: 16385), "^[A-Z]{2}$"))
    }

    @Test func otherPatternsAndSchemaContextsKeepExistingHandling() {
        for pattern in ["[A-Z]{2}", "^[A-Z]{2}", "^[A-Z]{2,3}$", "^[A-Z]{0}$", "^[A-Z]{02}$",
                        "^[A-Z]{129}$", "^[A-Z]{2}|US$", "^[a-zA-Z]{2}$", "^([A-Z]+)+$",
                        "^[A-Z]{+2}$", "^[A-Z]{２}$", "^[A-Z]{2}$\n"] {
            #expect(!rejects("Paris", pattern))
        }
        let pattern = "^[A-Z]{2}$"
        #expect(!rejects("Paris", pattern, name: "K", declaredName: "K"))
        #expect(!rejects("Paris", pattern, name: "town"))
        #expect(!rejects("Paris", pattern, name: "e\u{301}", declaredName: "é"))
        #expect(!rejects("Paris", pattern, root: ["$schema": .string("custom")]))
        #expect(!rejects("Paris", pattern, root: ["$ref": .string("#/$defs/location")]))
        #expect(!rejects("Paris", pattern, property: ["$ref": .string("#/$defs/country")]))
        #expect(!rejects("Paris", pattern, property: ["$schema": .string("custom")]))
        #expect(rejects("Paris", pattern, root: ["$schema": .string("http://json-schema.org/draft-07/schema#")]))
    }
}
