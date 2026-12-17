// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// Regression tests for widened JSON grammars on Qwen strict/lenient calls.
///
/// `QwenStrictToolSchema.widened` promises that only nodes the compiled subset
/// cannot spell admit more; types stay held. `FlintJSONGrammar.Widening.typed`
/// used to map `"integer"` to `.number`, so a nested integer admitted fractions
/// such as `1.5` while `ToolConstraintValidation` (JSON Schema `integer`)
/// rejects them. Only the root conversion masked this for a top-level integer.
@Suite("Widened nested integer grammar")
struct WidenedNestedIntegerGrammarTests {
    private static let markers = QwenStrictToolGrammar.forbiddenMarkers
    private static let family = QwenStrictToolGrammar.profile.family

    private static func json(_ text: String) throws -> MLXLMCommon.JSONValue {
        try JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: Data(text.utf8))
    }

    private static func grammar(_ schema: String) throws -> FlintJSONGrammar {
        let value = try Self.json(schema)
        let held = QwenStrictToolSchema.widened(
            value, definitions: [:],
            conversion: QwenStrictToolSchema.parserConversion(value),
            forbidding: Self.markers, family: Self.family)
        guard case .json(let grammar)? = held else {
            Issue.record("\(schema) is not held as JSON")
            throw CancellationError()
        }
        return grammar
    }

    private static func admits(_ grammar: FlintJSONGrammar, _ text: String) -> Bool {
        var state = FlintJSONState(grammar: grammar)
        for byte in text.utf8 {
            guard state.consume(byte, grammar: grammar) else { return false }
        }
        return state.isComplete(grammar)
    }

    @Test func nestedIntegerPropertyRefusesFractions() throws {
        let schema = #"""
            {"type":"object","properties":{"n":{"type":"integer"}},
             "required":["n"],"patternProperties":{"^x":{"type":"string"}}}
            """#
        let grammar = try Self.grammar(schema)
        #expect(Self.admits(grammar, #"{"n": 2}"#))
        #expect(!Self.admits(grammar, #"{"n": 1.5}"#), "an integer property admits no fraction")
        #expect(!Self.admits(grammar, #"{"n": "2"}"#), "an integer property admits no string")
    }

    @Test func integerGrammarIsConservativeForIntegralFloatSpellings() throws {
        let schema = #"""
            {"type":"object","properties":{"n":{"type":"integer"}},
             "required":["n"],"patternProperties":{"^x":{"type":"string"}}}
            """#
        let grammar = try Self.grammar(schema)
        // The broad validator accepts integral doubles such as 2.0 and 2e0.
        // The narrowed grammar deliberately accepts only integer JSON syntax,
        // refusing these valid-but-noncanonical spellings rather than admitting
        // anything validation rejects (same as a root integer parameter).
        #expect(Self.admits(grammar, #"{"n": 2}"#))
        #expect(!Self.admits(grammar, #"{"n": 2.0}"#), "integral decimal spelling stays refused")
        #expect(!Self.admits(grammar, #"{"n": 2e0}"#), "integral exponent spelling stays refused")
    }

    @Test func integerInsideArrayItemsRefusesFractions() throws {
        let schema = #"""
            {"type":"array","items":{"type":"object","properties":{"n":{"type":"integer"}},
             "required":["n"],"additionalProperties":false}}
            """#
        let grammar = try Self.grammar(schema)
        #expect(Self.admits(grammar, #"[{"n": 2}]"#))
        #expect(!Self.admits(grammar, #"[{"n": 2.5}]"#), "an integer item field admits no fraction")
    }
}
