// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

@Suite("The schemas whose Qwen4 calls may stream")
struct Qwen4StreamedCallCoverageTests {
    private typealias F = Qwen4StreamFixture

    private static func covers(_ parameters: String) throws -> Bool {
        Qwen4StreamedCallCoverage.covers(
            try JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: Data(parameters.utf8)))
    }

    private static func object(_ property: String, _ rest: String = "") -> String {
        #"{"type":"object","properties":{"a":\#(property)}\#(rest)}"#
    }

    @Test(arguments: [
        #"{"type":"string"}"#, #"{"type":"string","description":"d","title":"t","default":"x","examples":["y"]}"#,
        #"{"type":"string","enum":["a","null","1","é"]}"#, #"{"type":"boolean"}"#, #"{"type":"number"}"#,
        #"{"type":"integer"}"#, #"{"type":"integer","minimum":0,"maximum":9007199254740991}"#,
        #"{"type":"integer","exclusiveMinimum":0,"exclusiveMaximum":10}"#,
        #"{"type":"array","items":{"type":"string"}}"#,
        #"{"type":"array","items":{"type":"array","items":{"type":"integer"}},"minItems":1,"maxItems":16}"#,
        #"{"type":"object","properties":{"b":{"type":"string","enum":["x"]}},"required":["b"]}"#,
    ])
    func covered(property: String) throws { #expect(try Self.covers(Self.object(property)), "\(property)") }

    @Test(arguments: [
        "true", "{}", #"{"description":"any"}"#, #"{"type":["string","null"]}"#, #"{"type":"STRING"}"#,
        #"{"type":"null"}"#, #"{"type":"string","nullable":true}"#, #"{"type":"string","minLength":1}"#,
        #"{"type":"string","maxLength":9}"#, #"{"type":"string","pattern":"^a"}"#, #"{"type":"string","format":"date"}"#,
        #"{"type":"string","format":"regex"}"#, #"{"type":"string","format":"int32"}"#, #"{"type":"string","const":"a"}"#,
        #"{"type":"string","enum":[]}"#, #"{"type":"string","enum":["a",1]}"#, #"{"type":"string","enum":["a",null]}"#,
        #"{"type":"string","enum":["a\n"]}"#, #"{"type":"string","enum":["</parameter>"]}"#, #"{"type":"string","enum":[""]}"#,
        #"{"type":"string","x-note":1}"#, #"{"enum":["a"]}"#, #"{"type":"number","minimum":0}"#,
        #"{"type":"number","multipleOf":0.1}"#, #"{"type":"integer","multipleOf":2}"#, #"{"type":"integer","enum":[1]}"#,
        #"{"type":"integer","minimum":5,"maximum":4}"#, #"{"type":"integer","minimum":0.5}"#,
        #"{"type":"integer","minimum":0,"exclusiveMinimum":true}"#, #"{"type":"integer","exclusiveMinimum":9007199254740992}"#,
        #"{"type":"integer","exclusiveMinimum":-288230376151711744}"#, #"{"type":"integer","minimum":2000000000000000000}"#,
        #"{"type":"array"}"#, #"{"type":"array","items":true}"#, #"{"type":"array","items":[{"type":"string"}]}"#,
        #"{"type":"array","items":{"type":"integer","minimum":5}}"#, #"{"type":"array","items":{"type":"string"},"maxItems":17}"#,
        #"{"type":"array","items":{"type":"string"},"uniqueItems":true}"#,
        #"{"type":"array","items":{"type":"string"},"minItems":3,"maxItems":2}"#,
        #"{"type":"object"}"#, #"{"type":"object","properties":{}}"#,
        #"{"type":"object","properties":{"b":{"type":"integer","maximum":3}}}"#,
        #"{"type":"object","properties":{"b":{"type":"string"}},"additionalProperties":{"type":"string"}}"#,
        #"{"anyOf":[{"type":"string"},{"type":"null"}]}"#, ##"{"$ref":"#/$defs/x"}"##,
        #"{"type":"string","anyOf":[{"type":"string"}]}"#,
    ])
    func held(property: String) throws { #expect(try !Self.covers(Self.object(property)), "\(property)") }

    @Test func roots() throws {
        let text = #"{"type":"string"}"#
        for covered in ["", #","required":["a"]"#, #","required":[],"additionalProperties":false"#,
                        #","additionalProperties":true,"$schema":"https://json-schema.org/draft/2020-12/schema""#,
                        #","description":"d""#] {
            #expect(try Self.covers(Self.object(text, covered)), "\(covered)")
        }
        for held in [#","required":["b"]"#, #","required":"a""#, #","additionalProperties":{"type":"string"}"#,
                     #","minProperties":1"#, #","dependencies":{"a":["b"]}"#, #","$defs":{}"#, #","$id":"x""#,
                     #","anyOf":[{"required":["a"]}]"#, #","patternProperties":{}"#, #","nullable":true"#] {
            #expect(try !Self.covers(Self.object(text, held)), "\(held)")
        }
        #expect(try Self.covers(#"{"type":"object","properties":{}}"#), "a tool without arguments")
        // The Kelvin sign is not the letter K, though Swift compares them equal.
        for inner in [#"{"type":"object","properties":{"K":{"type":"string"}},"required":["\u212A"]}"#] {
            #expect(try !Self.covers(inner))
            #expect(try !Self.covers(Self.object(inner)))
        }
        #expect(try !Self.covers(#"{"type":"OBJECT","properties":{"a":{"type":"string"}}}"#))
        #expect(try !Self.covers(#"{"properties":{"a":{"type":"string"}}}"#))
        #expect(!Qwen4StreamedCallCoverage.covers(nil))
        for name in ["constructor", "__proto__", "toString", "a b", "é", "a.b", ""] {
            #expect(try !Self.covers(#"{"type":"object","properties":{"\#(name)":{"type":"string"}}}"#), "\(name)")
        }
    }

    /// A schema on the list whose grammar had to be relaxed is held all the
    /// same: here arrays nested past the grammar's complexity limit.
    @Test func aToolTheGrammarDoesNotHoldAsDeclaredIsHeld() async throws {
        var nested = #"{"type":"string"}"#
        for _ in 0..<5 { nested = #"{"type":"array","items":\#(nested)}"# }
        let deep = Self.object(nested)
        #expect(try Self.covers(deep))
        let alone = try F(tools: F.tools([("deep", deep)]))
        #expect(alone.constraint?.schema.toolsHeldAsDeclared.isEmpty == true)
        guard case .holds(.schema)? = alone.delivery() else {
            Issue.record("a relaxed declaration streamed")
            return
        }
        let both = try F(tools: F.tools([("deep", deep), ("plain", Self.object(#"{"type":"string"}"#))]))
        #expect(both.constraint?.schema.toolsHeldAsDeclared == ["plain"])
        let text = F.frame("plain", [("a", "x")]) + "\n" + F.frame("deep", [("a", "[[[[[\"y\"]]]]]")])
        let counters = Qwen4StreamedCallCounters()
        let served = await both.serve(F.pieces(text, 1), both.delivery(counters))
        #expect(served.error == nil && served.calls.map(\.name) == ["plain", "deep"])
        #expect(Set(counters.snapshot.keys.map(\.outcome)) == [.streamed, .held])
    }

    /// The sampler's own states follow `text`, byte by byte.
    private static func accepts(_ text: String, _ constraint: QwenStrictToolConstraint) -> Bool {
        var state = constraint.initialState
        for token in QwenByteTestTokenizer.tokens(text) {
            guard let next = constraint.nextState(state: state, tokenID: token) else { return false }
            state = next
        }
        return true
    }

    /// Random values of every covered shape, spelled every way the grammar
    /// admits: each call the grammar accepts streams, is the call that was
    /// held before byte for byte, and satisfies its declaration.
    @Test(arguments: 0..<8)
    func everyCallTheGrammarAcceptsIsTheHeldCall(seed: UInt64) async throws {
        var random = Qwen4FuzzGenerator(seed: 0x5134_0000 &+ seed)
        var relaxed = 0
        defer { #expect(relaxed <= 10) }
        for _ in 0..<40 {
            let schema = Qwen4CoveredSchemaFuzz.object(depth: 0, &random)
            let fixture = try F(tools: F.tools([("t", schema.json)]))
            #expect(Qwen4StreamedCallCoverage.covers(fixture.prepared.declaredTools?.first?.function.parameters),
                    "\(schema.json)")
            let text = schema.frame("t", &random)
            let constraint = try #require(fixture.constraint)
            #expect(Self.accepts(text, constraint), "\(schema.json)\n\(text)")
            // Arrays nested past the grammar's complexity limit are relaxed, so held.
            guard constraint.schema.toolsHeldAsDeclared == ["t"] else {
                relaxed += 1
                continue
            }
            let counters = Qwen4StreamedCallCounters()
            let size = [1, 2, 5, 17, 100_000].randomElement(using: &random)!
            let streamed = await fixture.serve(F.pieces(text, size), fixture.delivery(counters))
            let held = await fixture.serve([text], .holds(.switchedOff))
            #expect(streamed.error == nil && held.error == nil, "\(schema.json)\n\(text)")
            let (left, right) = (streamed.calls.first?.arguments ?? "-", held.calls.first?.arguments ?? "+")
            #expect(left.utf8.elementsEqual(right.utf8), "\(schema.json)\n\(text)\n\(left)\n\(right)")
            #expect(counters.snapshot.values.reduce(0, +) == 1 && counters.snapshot.keys.first?.outcome == .streamed,
                    "\(schema.json)\n\(text)")
        }
    }
}

struct Qwen4FuzzGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Random covered schemas and the texts of random calls to them.
indirect enum Qwen4CoveredSchemaFuzz {
    case text, choice([String]), boolean, number, integer(ClosedRange<Int>?), array(Qwen4CoveredSchemaFuzz, Int, Int?)
    case members([(name: String, value: Qwen4CoveredSchemaFuzz, required: Bool)], closed: Bool?)

    static let names = ["a", "b", "path", "new_string", "X-1", "null", "type", "properties"]

    static func object(depth: Int, _ random: inout Qwen4FuzzGenerator) -> Self {
        let count = Int.random(in: 1...4, using: &random)
        return .members(names.shuffled(using: &random).prefix(count).map { name in
            (name, value(depth: depth + 1, &random), Bool.random(using: &random))
        }, closed: [nil, true, false].randomElement(using: &random)!)
    }

    static func value(depth: Int, _ random: inout Qwen4FuzzGenerator) -> Self {
        switch Int.random(in: 0..<(depth < 4 ? 8 : 5), using: &random) {
        case 0, 1: return .text
        case 2: return .choice([["x", "xy", "null"], ["true", "é", "1"], ["a b", "a\"b", "<b>"]].randomElement(using: &random)!)
        case 3: return Bool.random(using: &random) ? .boolean : .number
        case 4: return .integer(depth == 1 ? [nil, 0...9, -5...120, 10...999_999_999_999].randomElement(using: &random)! : nil)
        case 5, 6:
            let low = Int.random(in: 0...2, using: &random)
            return .array(value(depth: depth + 1, &random), low, Bool.random(using: &random) ? low + 3 : nil)
        default: return object(depth: depth, &random)
        }
    }

    private static func quoted(_ text: String) -> String { String(decoding: FlintJSONGrammar.spelling(text), as: UTF8.self) }

    var json: String {
        switch self {
        case .text: return #"{"type":"string","description":"d"}"#
        case .choice(let values): return #"{"type":"string","enum":[\#(values.map(Self.quoted).joined(separator: ","))]}"#
        case .boolean: return #"{"type":"boolean"}"#
        case .number: return #"{"type":"number"}"#
        case .integer(let range):
            return #"{"type":"integer"\#(range.map { #","minimum":\#($0.lowerBound),"maximum":\#($0.upperBound)"# } ?? "")}"#
        case .array(let items, let low, let high):
            return #"{"type":"array","items":\#(items.json),"minItems":\#(low)\#(high.map { #","maxItems":\#($0)"# } ?? "")}"#
        case .members(let members, let closed):
            let properties = members.map { #""\#($0.name)":\#($0.value.json)"# }.joined(separator: ",")
            let required = members.filter(\.required).map { #""\#($0.name)""# }.joined(separator: ",")
            return #"{"type":"object","properties":{\#(properties)},"required":[\#(required)]"#
                + (closed.map { #","additionalProperties":\#(!$0)"# } ?? "") + "}"
        }
    }

    static let texts = [
        "", " ", "\n", "\n\n", "a\n", "\na", "a\r", "\r\n", "null", "None", "true", "1", "1.0", "-0", "1e400", "{\"a\":1}", "[1]",
        "\"", "\\", "\\u0041", "\t\u{0}\u{1F}", "a/b", "é", "e\u{301}", "\u{1F600}", "\u{FEFF}x", "\u{2028}", "</parameter>",
        "</parameter> x", "\n</parameter>\n", "<parameter=a>", "</function>", "</param", "<", "<tool", "a</parameter>\n<b", "日本語\n\n  end ",
    ]

    /// The value as the model writes it: text as it is, anything else JSON
    /// with the whitespace JSON allows.
    func written(isParameter: Bool, _ random: inout Qwen4FuzzGenerator) -> String {
        func gap(_ random: inout Qwen4FuzzGenerator) -> String { ["", "", " ", "\n  ", "\t"].randomElement(using: &random)! }
        switch self {
        case .text:
            var text = ""
            repeat {
                text = (0..<Int.random(in: 1...3, using: &random)).map { _ in Self.texts.randomElement(using: &random)! }.joined()
                // That spelling is a real boundary: the next parameter or the call's end.
            } while text.range(of: #"</parameter>[ \t\r\n]*(<parameter=|</function>)"#, options: .regularExpression) != nil
            return isParameter ? text : Self.quoted(text.replacingOccurrences(of: "</parameter>", with: "</p>"))
        case .choice(let values):
            let value = values.randomElement(using: &random)!
            return isParameter ? value : Self.quoted(value)
        case .boolean: return Bool.random(using: &random) ? "true" : "false"
        case .number: return ["0", "-0", "1", "2.50", "-1.25e-7", "1E+9", "1e99", "0.1", "123456789012345678901234567890", "3.0"].randomElement(using: &random)!
        case .integer(let range?): return String(Int.random(in: range, using: &random))
        case .integer(nil): return ["0", "-0", "7", "-12", "999999999999999"].randomElement(using: &random)!
        case .array(let items, let low, let high):
            let count = Int.random(in: low...(high ?? low + 5), using: &random)
            return "[" + (0..<count).map { _ in gap(&random) + items.written(isParameter: false, &random) + gap(&random) }
                .joined(separator: ",") + "]"
        case .members(let members, _):
            let chosen = members.filter { $0.required || Bool.random(using: &random) }.shuffled(using: &random)
            return "{" + chosen.map {
                gap(&random) + #""\#($0.name)""# + gap(&random) + ":" + gap(&random)
                    + $0.value.written(isParameter: false, &random) + gap(&random)
            }.joined(separator: ",") + "}"
        }
    }

    func frame(_ name: String, _ random: inout Qwen4FuzzGenerator) -> String {
        guard case .members(let members, _) = self else { return "" }
        let chosen = members.filter { $0.required || Bool.random(using: &random) }.shuffled(using: &random)
        return Qwen4StreamFixture.frame(name, chosen.map { ($0.name, $0.value.written(isParameter: true, &random)) })
    }
}
