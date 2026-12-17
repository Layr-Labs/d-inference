import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DARKBLOOM_FLINT_SURROGATE_PAIRS` (TESTAUDIT D7-S2): Flint's JSON string
/// grammar admits a `\uXXXX` escape exactly as `JSONDecoder` reads one, so a
/// constrained answer never holds a lone surrogate escape that the answer
/// check's decoder refuses (a 422 on a value the grammar itself wrote).
@Suite("Flint JSON strings: surrogate escapes as JSONDecoder reads them")
struct FlintJSONSurrogatePairsTests {
    static func grammar(pairs: Bool) throws -> FlintJSONGrammar {
        var grammar = try FlintJSONGrammar(schema: nil, forbidding: [], family: "test")
        grammar.pairsSurrogates = pairs
        return grammar
    }

    /// `{"s":"<inner>"}` is one complete value of `grammar`.
    static func admits(_ grammar: FlintJSONGrammar, _ inner: String) -> Bool {
        var state = FlintJSONState(grammar: grammar)
        for byte in "{\"s\":\"\(inner)\"}".utf8 {
            guard state.consume(byte, grammar: grammar) else { return false }
        }
        return state.isComplete(grammar)
    }

    static func decodes(_ inner: String) -> Bool {
        (try? JSONDecoder().decode([String: String].self, from: Data("{\"s\":\"\(inner)\"}".utf8))) != nil
    }

    static func escape(_ value: Int, upper: Bool = true) -> String {
        "\\u" + String(format: upper ? "%04X" : "%04x", value)
    }

    @Test("the switch is on unless 0/false/no/off, fixed per grammar, and forwarded")
    func switchParsing() throws {
        let key = FlintJSONSurrogatePairs.environmentKey
        #expect(key == "DARKBLOOM_FLINT_SURROGATE_PAIRS")
        #expect(FlintJSONSurrogatePairs.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no\n"] {
            #expect(!FlintJSONSurrogatePairs.isEnabled([key: off]), "\(off.debugDescription)")
        }
        #expect(try FlintJSONGrammar(schema: nil, forbidding: [], family: "test").pairsSurrogates
            == FlintJSONSurrogatePairs.enabled)
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test("pairs admitted, lone surrogates refused, ordinary escapes unchanged")
    func cases() throws {
        let on = try Self.grammar(pairs: true)
        let off = try Self.grammar(pairs: false)
        for admitted in [#"\uD83D\uDE00"#, #"\ud83d\ude00"#, #"\uDBFF\uDFFF"#, #"\uD800\uDC00"#, #"\uD7FF"#, #"\uE000"#,
                         #"\uD000"#, #"\u0041"#, #"a\uD83D\uDE00b"#] {
            #expect(Self.admits(on, admitted), "\(admitted)")
            #expect(Self.decodes(admitted), "\(admitted)")
        }
        // TESTAUDIT D01 / D02, and a high surrogate not followed by its low one.
        for refused in [#"\ud800"#, #"a\udc00b"#, #"\uD83D"#, #"\uDE00"#, #"\uD83Dx"#, #"\uD83D\u0041"#,
                        #"\uD83D\uD83D"#, #"\uD83D\n"#, #"\uDE00\uD83D"#, #"\uDBFF\uE000"#] {
            #expect(!Self.admits(on, refused), "\(refused)")
            #expect(!Self.decodes(refused), "\(refused)")
            #expect(Self.admits(off, refused), "switched off, any \\uXXXX: \(refused)")
        }
    }

    /// The grammar and `JSONDecoder` agree on every single escape and on a
    /// high surrogate followed by a sweep of second escapes.
    @Test("admits exactly what JSONDecoder reads")
    func agreesWithTheDecoder() throws {
        let on = try Self.grammar(pairs: true)
        var mismatches: [String] = []
        func check(_ inner: String) {
            if Self.admits(on, inner) != Self.decodes(inner), mismatches.count < 5 { mismatches.append(inner) }
        }
        for value in 0...0xFFFF { check(Self.escape(value, upper: value % 2 == 0)) }
        for high in stride(from: 0xD800, through: 0xDBFF, by: 31) {
            for second in stride(from: 0, through: 0xFFFF, by: 257) { check(Self.escape(high) + Self.escape(second, upper: false)) }
            check(Self.escape(high) + "z")
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
    }
}
