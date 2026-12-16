// Copyright © 2026 Eigen Labs.
//
// Proven tests for the default-off O5-FUZZ strictness fixes:
// DARKBLOOM_GRAMMAR_STRICT_UNICODE (call-name and compiled-schema scalar
// identity; Flint JSON strings/keys only well-formed UTF-8) and
// DARKBLOOM_TOOL_SCHEMA_REF_UNION_TYPES (union branch type inference).
// The switch-off cases pin the parent behavior byte for byte.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Fuzz strictness flags: exact Unicode call names, compiled schema keys and enums, UTF-8, ref union types")
struct ToolCallFuzzStrictUnicodeTests {
    private typealias V = MLXLMCommon.JSONValue

    private static let strictTools = #"""
    [{"type":"function","function":{"name":"Key","strict":true,"parameters":{"type":"object",
      "properties":{"x":{"type":"string"},"Key":{"type":"string"}},"required":["x"],
      "additionalProperties":false}}}]
    """#

    private static let namedBody = StrictToolFixture.body(
        tools: strictTools, choice: #"{"type":"function","function":{"name":"Key"}}"#)

    private static func kelvinCall(arguments: [String: V] = ["x": .string("ok")]) -> ToolCall {
        ToolCall(function: .init(name: "\u{212A}ey", arguments: arguments))
    }

    @Test func theFlagsAreDefaultOffAndForwardedToTheLaunchAgent() {
        #expect(ToolConstraintValidation.strictUnicodeEnvironmentKey == "DARKBLOOM_GRAMMAR_STRICT_UNICODE")
        #expect(ToolSchemaRefResolution.refUnionTypesEnvironmentKey == "DARKBLOOM_TOOL_SCHEMA_REF_UNION_TYPES")
        #expect(ToolConstraintValidation.unionSiblingTypeEnvironmentKey == "DARKBLOOM_TOOL_SCHEMA_UNION_SIBLING_TYPE")
        for word in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingAutoCallRetry.isEnabled(word), "\(word ?? "unset")")
        }
        for word in ["1", "on", "true", "yes", " ON "] {
            #expect(InklingAutoCallRetry.isEnabled(word), word)
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolConstraintValidation.strictUnicodeEnvironmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolSchemaRefResolution.refUnionTypesEnvironmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolConstraintValidation.unionSiblingTypeEnvironmentKey))
    }

    @Test func streamingNameGateRejectsCanonicalEquivalentAliasOnlyWhenOn() {
        let allowed: Set<String> = ["Key"]
        #expect(ToolConstraintValidation.$exactUnicode.withValue(false) {
            ToolConstraintValidation.allowsDeclaredName("\u{212A}ey", in: allowed)
        })
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.allowsDeclaredName("\u{212A}ey", in: allowed)
        })
        #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.allowsDeclaredName("Key", in: allowed)
        })
    }

    @Test func canonicalEquivalentNamedCallIsAcceptedOffAndRefusedOn() throws {
        let (_, prepared) = try StrictToolFixture.prepared(Self.namedBody, modelType: "qwen3_5")
        let call = Self.kelvinCall()
        try ToolConstraintValidation.$exactUnicode.withValue(false) {
            try ToolConstraintValidation.validate([call], prepared: prepared)
            #expect(!ToolConstraintValidation.breaksDeclaration(call, prepared: prepared))
        }
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.$exactUnicode.withValue(true) {
                try ToolConstraintValidation.validate([call], prepared: prepared)
            }
        }
        #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.breaksDeclaration(call, prepared: prepared)
        })
        // The exact declared ASCII name still validates with the switch on.
        let exact = ToolCall(function: .init(name: "Key", arguments: ["x": .string("ok")]))
        try ToolConstraintValidation.$exactUnicode.withValue(true) {
            try ToolConstraintValidation.validate([exact], prepared: prepared)
            #expect(!ToolConstraintValidation.breaksDeclaration(exact, prepared: prepared))
        }
    }

    @Test func compiledSubsetSchemaUsesScalarIdentityWhenOnAndCanonicalLookupWhenOff() throws {
        let schema = try ToolConstraintSchemaCompiler.compileResponseSchema(.object([
            "type": .string("object"),
            "properties": .object([
                "Key": .object([
                    "type": .string("string"),
                    "enum": .array([.string("caf\u{E9}")]),
                ]),
                "Other": .object(["type": .string("string")]),
            ]),
            "required": .array([.string("Key")]),
            "additionalProperties": .bool(false),
        ]))
        let kelvinKey = V.object(["\u{212A}ey": .string("caf\u{E9}")])
        let decomposedEnum = V.object(["Key": .string("cafe\u{301}")])
        #expect(ToolConstraintValidation.satisfies(kelvinKey, schema: schema), "parent canonical key lookup")
        #expect(ToolConstraintValidation.satisfies(decomposedEnum, schema: schema), "parent canonical enum lookup")
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.satisfies(kelvinKey, schema: schema)
        }, "Kelvin-sign key is not the declared ASCII Key")
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.satisfies(decomposedEnum, schema: schema)
        }, "decomposed enum is not the declared precomposed scalar sequence")
        let exact = V.object(["Key": .string("caf\u{E9}")])
        #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.satisfies(exact, schema: schema)
        })
        // The broad validator is already scalar-identity exact in both modes.
        #expect(!ToolConstraintValidation.satisfies(kelvinKey, jsonSchema: .object([
            "type": .string("object"),
            "properties": .object(["Key": .object(["type": .string("string")])]),
            "required": .array([.string("Key")]),
            "additionalProperties": .bool(false),
        ])))
    }

    private static func flintGrammar() throws -> FlintJSONGrammar {
        try FlintJSONGrammar(schema: nil, forbidding: [], family: "test")
    }

    private static func flintAdmitsBytes(_ grammar: FlintJSONGrammar, _ bytes: [UInt8]) -> Bool {
        var state = FlintJSONState(grammar: grammar)
        for byte in bytes {
            guard state.consume(byte, grammar: grammar) else { return false }
        }
        return state.isComplete(grammar)
    }

    private static func stringPayload(_ inner: [UInt8]) -> [UInt8] {
        Array("{\"s\":\"".utf8) + inner + Array("\"}".utf8)
    }

    private static func keyPayload(_ inner: [UInt8]) -> [UInt8] {
        Array("{\"".utf8) + inner + Array("\":1}".utf8)
    }

    @Test func flintStringLexerRefusesInvalidUTF8OnlyWhenTheSwitchIsOn() throws {
        let grammar = try Self.flintGrammar()
        let invalid: [(String, [UInt8])] = [
            ("stray continuation", [0x80]),
            ("truncated two-byte", [0xC3]),
            ("truncated three-byte", [0xE2, 0x82]),
            ("overlong two-byte", [0xC0, 0xAF]),
            ("surrogate encoding", [0xED, 0xA0, 0x80]),
            ("above U+10FFFF", [0xF4, 0x90, 0x80, 0x80]),
            ("bad first continuation E0", [0xE0, 0x80, 0x80]),
            ("bad first continuation F0", [0xF0, 0x80, 0x80, 0x80]),
        ]
        for (label, bytes) in invalid {
            let payload = Self.stringPayload(bytes)
            #expect(ToolConstraintValidation.$exactUnicode.withValue(false) {
                Self.flintAdmitsBytes(grammar, payload)
            }, "parent permissive lexer admits \(label)")
            #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, payload)
            }, "strict lexer must refuse \(label)")
            let key = Self.keyPayload(bytes)
            #expect(ToolConstraintValidation.$exactUnicode.withValue(false) {
                Self.flintAdmitsBytes(grammar, key)
            }, "parent permissive key lexer admits \(label)")
            #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, key)
            }, "strict key lexer must refuse \(label)")
            #expect((try? JSONDecoder().decode([String: String].self, from: Data(payload))) == nil,
                    "JSONDecoder refuses \(label)")
        }
        // Well-formed scalars across every UTF-8 length still pass when on.
        for scalar in ["A", "\u{7F}", "caf\u{E9}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "\u{10FFFF}"] {
            let payload = Self.stringPayload(Array(scalar.utf8))
            #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, payload)
            }, "strict lexer refuses valid \(scalar.debugDescription)")
            #expect((try? JSONDecoder().decode([String: String].self, from: Data(payload))) != nil)
        }
    }

    @Test func unionSiblingTypeIsEnforcedOnlyWhenTheSwitchIsOn() {
        let stringAnyOf: V = .object([
            "type": .string("string"),
            "anyOf": .array([.object(["minLength": .int(1)])]),
        ])
        let objectAnyOf: V = .object([
            "type": .string("object"),
            "anyOf": .array([.object(["required": .array([.string("a")])])]),
        ])
        let stringOneOf: V = .object([
            "type": .string("string"),
            "oneOf": .array([.object(["minLength": .int(1)])]),
        ])
        let n16: V = .object([
            "type": .string("string"),
            "anyOf": .array([
                .object(["minLength": .int(1)]),
                .object(["type": .string("integer")]),
            ]),
        ])
        for (schema, value) in [
            (stringAnyOf, V.int(5)), (objectAnyOf, V.string("x")), (stringOneOf, V.int(5)), (n16, V.int(5)),
        ] {
            #expect(ToolConstraintValidation.$enforcesUnionSiblingType.withValue(false) {
                ToolConstraintValidation.satisfies(value, jsonSchema: schema)
            }, "parent path keeps accepting the invalid value")
            #expect(!ToolConstraintValidation.$enforcesUnionSiblingType.withValue(true) {
                ToolConstraintValidation.satisfies(value, jsonSchema: schema)
            }, "flag enforces conjunctive sibling type")
            #expect(ToolConstraintValidation.$enforcesUnionSiblingType.withValue(true) {
                ToolConstraintValidation.jsonSchemaVerdict(value, jsonSchema: schema) == .fail
            })
        }
        // A render-repaired union (sibling type matches a branch) keeps the repair exemption.
        let hint: V = .object([
            "type": .string("string"),
            "anyOf": .array([
                .object(["type": .string("string")]),
                .object(["type": .string("integer")]),
            ]),
        ])
        #expect(ToolConstraintValidation.$enforcesUnionSiblingType.withValue(true) {
            ToolConstraintValidation.satisfies(.int(5), jsonSchema: hint)
        })
    }

    @Test func refUnionTargetTypeInfersStringOnlyWhenTheSwitchIsOn() throws {
        let body = #"""
        {"model":"mimo","messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"V","parameters":{"type":"object","properties":{"v":{"$ref":"#/$defs/V"},"n":{"$ref":"#/$defs/N"}},"$defs":{"V":{"anyOf":[{"const":"a"},{"const":"b"}]},"N":{"anyOf":[{"type":["string","null"]},{"type":"null"}]}}}}}]}
        """#
        func propertyTypes() throws -> (v: String?, n: String?) {
            let out = ToolSchemaRefResolution.resolveBody(Data(body.utf8), mode: .typed)
            let root = try #require(try JSONSerialization.jsonObject(with: out) as? [String: Any])
            let tools = try #require(root["tools"] as? [[String: Any]])
            let function = try #require(tools.first?["function"] as? [String: Any])
            let parameters = try #require(function["parameters"] as? [String: Any])
            let properties = try #require(parameters["properties"] as? [String: Any])
            let v = try #require(properties["v"] as? [String: Any])
            let n = try #require(properties["n"] as? [String: Any])
            return (v["type"] as? String, n["type"] as? String)
        }
        let off = try ToolSchemaRefResolution.$refUnionTypes.withValue(false) { try propertyTypes() }
        #expect(off.v == "object" && off.n == "object", "parent union inference falls back to object")
        let on = try ToolSchemaRefResolution.$refUnionTypes.withValue(true) { try propertyTypes() }
        #expect(on.v == "string", "const union target inference")
        #expect(on.n == "string", "array type union target inference")
    }
}
