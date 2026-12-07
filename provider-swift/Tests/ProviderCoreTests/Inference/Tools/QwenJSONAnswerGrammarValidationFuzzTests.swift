// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// A constrained JSON answer is checked twice: Flint's grammar shapes it and
/// `JSONAnswerFormat.validate` checks the finished text. Whatever the grammar
/// lets out must pass the check, or a well-formed answer becomes a 422. Seeded
/// compiled-subset schemas (nested objects and arrays, enums, nullable,
/// `required`, `additionalProperties`), valid and mutated values with Unicode
/// edges, and every JSON spelling: whitespace, short and `\u` escapes in
/// either case, surrogate-pair escapes, number forms.
///
/// Off Mac A, 15,000 such answers were also judged by OpenRouter's validator
/// (QUAL's `exacto_validator`). Every answer both checks accept conforms, except
/// a `nullable: true` null, which is kept by decision. Lone surrogate escapes
/// were the only answers the grammar admitted and the check refused (D7-S2);
/// with `DARKBLOOM_FLINT_SURROGATE_PAIRS` the grammar admits none.
@Suite("Qwen JSON answers: what the grammar admits passes the check")
struct QwenJSONAnswerGrammarValidationFuzzTests {
    private typealias F = QwenAnswerFixture

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    indirect enum Shape {
        case object([(name: String, shape: Shape, required: Bool)], additional: Bool, nullable: Bool)
        case array(Shape, min: Int, max: Int?, nullable: Bool)
        case string(values: [String]?, nullable: Bool)
        case integer(values: [Int]?, nullable: Bool)
        case number(nullable: Bool)
        case boolean(nullable: Bool)
    }

    indirect enum Value {
        case null, bool(Bool), number(String), string(String)
        case array([Value]), object([(String, Value)])
    }

    static let edges = [
        "plain", "", "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F469}\u{200D}\u{1F4BB}",
        "\u{1F600}", "line\nbreak", "tab\there", "quote\"inside", "back\\slash", "slash/", "\u{2028}\u{2029}",
        "\u{0}nul", "\u{7F}del", "\u{FEFF}bom", "\u{212A}elvin", "<think>", "</tool_call>", "\u{10FFFF}", "\r\n",
    ]
    static let names = ["a", "b", "id", "name", "count", "x-y", "k_9", "Key", "note", "list"]

    struct Generator {
        var rng: SplitMix
        mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &rng) }
        mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < p }
        mutating func pick<T>(_ xs: [T]) -> T { xs[int(0...(xs.count - 1))] }

        mutating func shape(depth: Int) -> Shape {
            let nullable = chance(0.15)
            switch int(0...(depth >= 3 ? 3 : 5)) {
            case 0: return .string(values: chance(0.3) ? (0..<int(1...3)).map { _ in pick(edges) } : nil,
                                   nullable: nullable)
            case 1: return .integer(values: chance(0.3) ? (0..<int(1...3)).map { _ in int(-99...99) } : nil,
                                    nullable: nullable)
            case 2: return .number(nullable: nullable)
            case 3: return .boolean(nullable: nullable)
            case 4:
                let low = int(0...2)
                return .array(shape(depth: depth + 1), min: low, max: chance(0.6) ? low + int(0...3) : nil,
                              nullable: nullable)
            default:
                var used = Set<String>(), members: [(String, Shape, Bool)] = []
                for _ in 0..<int(1...4) {
                    let name = pick(names)
                    if used.insert(name).inserted { members.append((name, shape(depth: depth + 1), chance(0.6))) }
                }
                return .object(members, additional: chance(0.3), nullable: nullable)
            }
        }

        mutating func type(_ name: String, _ nullable: Bool) -> String {
            guard nullable else { return #""type":"\#(name)""# }
            return chance(0.5) ? #""type":["\#(name)","null"]"# : #""type":"\#(name)","nullable":true"#
        }

        mutating func schema(_ shape: Shape) -> String {
            switch shape {
            case .object(let members, let additional, let nullable):
                let properties = members.map { "\(quoted($0.name)):\(schema($0.shape))" }.joined(separator: ",")
                let required = members.filter(\.required).map { quoted($0.name) }
                return "{\(type("object", nullable)),\"properties\":{\(properties)}"
                    + (required.isEmpty ? "" : ",\"required\":[\(required.joined(separator: ","))]")
                    + ",\"additionalProperties\":\(additional)}"
            case .array(let items, let min, let max, let nullable):
                return "{\(type("array", nullable)),\"items\":\(schema(items))"
                    + (min > 0 ? ",\"minItems\":\(min)" : "") + (max.map { ",\"maxItems\":\($0)" } ?? "") + "}"
            case .string(let values, let nullable):
                return "{\(type("string", nullable))"
                    + (values.map { ",\"enum\":[\($0.map(quoted).joined(separator: ","))]" } ?? "") + "}"
            case .integer(let values, let nullable):
                return "{\(type("integer", nullable))"
                    + (values.map { ",\"enum\":[\($0.map(String.init).joined(separator: ","))]" } ?? "") + "}"
            case .number(let nullable): return "{\(type("number", nullable))}"
            case .boolean(let nullable): return "{\(type("boolean", nullable))}"
            }
        }

        /// A value the schema admits; plain digits only, at most 15 of them.
        mutating func value(_ shape: Shape) -> Value {
            switch shape {
            case .object(let members, _, let nullable):
                if nullable, chance(0.2) { return .null }
                var out = members.filter { $0.required || chance(0.5) }.map { ($0.name, value($0.shape)) }
                out.shuffle(using: &rng)
                return .object(out)
            case .array(let items, let min, let max, let nullable):
                if nullable, chance(0.2) { return .null }
                return .array((0..<int(min...(max ?? min + 3))).map { _ in value(items) })
            case .string(let values, let nullable):
                // An `enum` admits null only by listing it, which these never do.
                if nullable, values == nil, chance(0.2) { return .null }
                return .string(values.map { pick($0) } ?? pick(edges))
            case .integer(let values, let nullable):
                if nullable, values == nil, chance(0.2) { return .null }
                return .number(values.map { String(pick($0)) } ?? pick(["0", "-7", "42", "999999999999999"]))
            case .number(let nullable):
                if nullable, chance(0.2) { return .null }
                return .number(pick(["1.5", "-0.25", "3", "2.5E-2", "1e3", "6.02e23", "-0"]))
            case .boolean(let nullable):
                if nullable, chance(0.2) { return .null }
                return .bool(chance(0.5))
            }
        }

        /// Breaks the value or leaves it valid; either way the check decides.
        mutating func mutate(_ value: Value) -> Value {
            switch value {
            case .object(var members) where !members.isEmpty:
                let index = int(0...(members.count - 1))
                if chance(0.3) { members.remove(at: index) } else { members[index].1 = mutate(members[index].1) }
                return .object(members)
            case .array(var items) where !items.isEmpty:
                let index = int(0...(items.count - 1))
                if chance(0.3) { items.append(items[index]) } else { items[index] = mutate(items[index]) }
                return .array(items)
            case .string: return pick([.number("7"), .string("not-in-enum")])
            case .number: return pick([.string("7"), .number("7.5"), .number("424242")])
            case .bool, .null: return .string("x")
            default: return value
            }
        }

        mutating func space() -> String { chance(0.6) ? "" : pick([" ", "\n", "\t", "\r\n", "\n  "]) }

        mutating func spell(_ text: String, lone: Bool) -> String {
            func hex(_ value: UInt32, upper: Bool) -> String {
                let digits = String(value, radix: 16)
                let padded = String(repeating: "0", count: 4 - digits.count) + digits
                return "\\u" + (upper ? padded.uppercased() : padded)
            }
            var out = "\""
            for scalar in text.unicodeScalars {
                let value = scalar.value, upper = chance(0.3)
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += chance(0.7) ? "\\n" : hex(value, upper: upper)
                case "\t": out += chance(0.7) ? "\\t" : hex(value, upper: upper)
                case "\r": out += chance(0.7) ? "\\r" : hex(value, upper: upper)
                case "/": out += chance(0.3) ? "\\/" : "/"
                default:
                    if value < 0x20 {
                        out += hex(value, upper: upper)
                    } else if value > 0xFFFF, chance(0.3) {
                        let offset = value - 0x10000
                        out += hex(0xD800 + (offset >> 10), upper: upper) + hex(0xDC00 + (offset & 0x3FF), upper: upper)
                    } else if value >= 0x80, value <= 0xFFFF, chance(0.25) {
                        out += hex(value, upper: upper)
                    } else {
                        out.unicodeScalars.append(scalar)
                    }
                }
            }
            if lone { out += pick(["\\ud83d", "\\udc00", "\\uD800x"]) }
            return out + "\""
        }

        /// `lone`: write one lone surrogate escape into the first string; cleared once written.
        mutating func spell(_ value: Value, lone: inout Bool) -> String {
            switch value {
            case .null: return "null"
            case .bool(let flag): return flag ? "true" : "false"
            case .number(let text): return text
            case .string(let text):
                defer { lone = false }
                return spell(text, lone: lone)
            case .array(let items):
                return "[" + space() + items.map { spell($0, lone: &lone) + space() }.joined(separator: "," + space()) + "]"
            case .object(let members):
                return "{" + space() + members.map {
                    spell($0.0, lone: false) + space() + ":" + space() + spell($0.1, lone: &lone) + space()
                }.joined(separator: "," + space()) + "}"
            }
        }
    }

    static func quoted(_ text: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// The plainest spelling: no whitespace, only the escapes JSON requires (short forms, else `\u00xx`).
    static func plain(_ value: Value) -> String {
        switch value {
        case .null: return "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let text): return text == "-0" ? "0" : text
        case .string(let text): return plainString(text)
        case .array(let items): return "[" + items.map(plain).joined(separator: ",") + "]"
        case .object(let members):
            return "{" + members.map { plainString($0.0) + ":" + plain($0.1) }.joined(separator: ",") + "}"
        }
    }

    static func plainString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    let digits = String(scalar.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    static func admits(_ text: String, _ format: JSONAnswerFormat) -> Bool {
        var state = FlintJSONState(grammar: format.grammar)
        for byte in text.utf8 where !state.consume(byte, grammar: format.grammar) { return false }
        return state.isComplete(format.grammar)
    }

    struct Answer {
        var format: JSONAnswerFormat
        var text: String
        var plain: String
        var lone: Bool
        var mutated: Bool
    }

    /// Nil when the drawn schema is outside the compiled subset.
    static func answer(_ seed: UInt64) throws -> Answer? {
        var generator = Generator(rng: SplitMix(state: seed))
        let jsonObject = generator.chance(0.1)
        let shape: Shape = jsonObject
            ? .object([("a", generator.shape(depth: 1), true)], additional: true, nullable: false)
            : generator.shape(depth: 0)
        let format = jsonObject ? F.jsonObject : F.schemaFormat(generator.schema(shape))
        guard let answerFormat = try? F.answerFormat(format) else { return nil }
        var value = generator.value(shape)
        let mutated = generator.chance(0.4)
        if mutated { value = generator.mutate(value) }
        var lone = generator.chance(0.1)
        let wanted = lone
        let text = generator.space() + generator.spell(value, lone: &lone) + generator.space()
        return Answer(format: answerFormat, text: text, plain: plain(value), lone: wanted && !lone, mutated: mutated)
    }

    static let seeds: [UInt64] = Array(1...1500)

    @Test func whateverTheGrammarAdmitsPassesTheCheck() throws {
        var admitted = 0
        var lone = 0
        for seed in Self.seeds {
            guard let answer = try Self.answer(seed) else { continue }
            if answer.lone { lone += 1 }
            guard Self.admits(answer.text, answer.format) else { continue }
            admitted += 1
            // D7-S2, fixed (`DARKBLOOM_FLINT_SURROGATE_PAIRS`): the grammar admits no
            // lone surrogate escape, the only answers it admitted and the check refused.
            #expect(!answer.lone, "seed \(seed): a lone surrogate escape admitted: \(answer.text.debugDescription)")
            #expect(throws: Never.self, "seed \(seed): \(answer.text.debugDescription)") {
                try answer.format.validate(content: answer.text, finishReason: "stop")
            }
        }
        #expect(admitted > 300, "the fuzz reaches the check (\(admitted) admitted)")
        #expect(lone > 0, "the fuzz writes lone surrogate escapes (\(lone))")
    }

    /// Every unmutated value has a spelling the grammar admits: the plainest one.
    @Test func aValidValueHasAnAdmittedSpelling() throws {
        for seed in Self.seeds {
            guard let answer = try Self.answer(seed), !answer.mutated else { continue }
            #expect(Self.admits(answer.plain, answer.format), "seed \(seed): \(answer.plain.debugDescription)")
            #expect(throws: Never.self, "seed \(seed)") {
                try answer.format.validate(content: answer.plain, finishReason: "stop")
            }
        }
    }
}
