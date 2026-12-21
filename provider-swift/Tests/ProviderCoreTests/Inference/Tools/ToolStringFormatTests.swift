// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `ToolStringFormat`: the call grammars under `ToolCallSchemaGuard` spell a
/// string's `format` with an automaton whose every spelling OpenRouter's
/// validator (`@cfworker/json-schema`, `CfworkerFormat`) accepts.
@Suite("Tool string formats: spelled within OpenRouter's validator")
struct ToolStringFormatTests {
    /// A fixed-seed generator, so every run samples the same spellings.
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Fewest bytes from each state to an accepting one (`Int.max`: none).
    static func distances(_ automaton: ToolStringFormatAutomaton) -> [Int] {
        var distances = automaton.accepting.map { $0 ? 0 : Int.max }
        var changed = true
        while changed {
            changed = false
            for state in 0 ..< automaton.stateCount where distances[state] != 0 {
                for transition in automaton.transitions[state] {
                    let next = distances[Int(transition.target)]
                    if next != Int.max, next + 1 < distances[state] {
                        distances[state] = next + 1
                        changed = true
                    }
                }
            }
        }
        return distances
    }

    /// A random spelling: random transitions until an accepting state stops
    /// it, heading for the nearest accepting state past `soft` bytes.
    static func sample(_ automaton: ToolStringFormatAutomaton, _ distances: [Int], soft: Int,
                       using random: inout SplitMix64) -> [UInt8] {
        var state = ToolStringFormatAutomaton.start
        var bytes: [UInt8] = []
        while true {
            if automaton.accepts(state), bytes.count >= soft || Int.random(in: 0 ..< 8, using: &random) == 0 {
                return bytes
            }
            var options = automaton.transitions[Int(state)]
            if options.isEmpty { return bytes }
            if bytes.count >= soft {
                let nearest = options.map { distances[Int($0.target)] }.min()!
                options = options.filter { distances[Int($0.target)] == nearest }
            }
            let transition = options.randomElement(using: &random)!
            bytes.append(UInt8.random(in: transition.range, using: &random))
            state = transition.target
        }
    }

    @Test(arguments: ToolStringFormat.allCases)
    func everySpellingPassesOpenRoutersCheck(_ format: ToolStringFormat) {
        let automaton = format.automaton
        let distances = Self.distances(automaton)
        #expect(distances.allSatisfy { $0 != Int.max }, "every state reaches an accepting one")
        var random = SplitMix64(state: format.rawValue.utf8.reduce(17) { $0 &* 31 &+ UInt64($1) })
        var refused: [String] = []
        for index in 0 ..< 2_000 {
            let bytes = Self.sample(automaton, distances, soft: [4, 12, 40, 120][index % 4], using: &random)
            guard let text = String(bytes: bytes, encoding: .utf8) else {
                refused.append("not UTF-8: \(bytes)")
                continue
            }
            // `email` and `hostname` leave their length limits to the check.
            if [.email, .hostname].contains(format), bytes.count > 60 { continue }
            if CfworkerFormat.satisfied(text, format: format.rawValue) != true { refused.append(text) }
        }
        #expect(refused.isEmpty, "\(format.rawValue): \(refused.prefix(5))")
    }

    /// No spelling holds a control byte, DEL or `<` (every Gemma and Qwen
    /// marker opens with it), so none spells a marker or a line break.
    @Test(arguments: ToolStringFormat.allCases)
    func noSpellingHoldsAMarkerOpenerOrAControlByte(_ format: ToolStringFormat) {
        for transition in format.automaton.transitions.joined() {
            #expect(transition.range.lowerBound >= 0x20, "\(format.rawValue)")
            #expect(!transition.range.contains(0x3C) && !transition.range.contains(0x7F), "\(format.rawValue)")
        }
    }

    static let spelled: [ToolStringFormat: [String]] = [
        .date: ["2026-12-20", "2024-02-29", "2000-02-29", "1999-12-31"],
        .time: ["07:15:00Z", "23:59:59.123456+05:30", "12:00:00-08:00"],
        .dateTime: ["2026-12-20T07:15:00Z", "2026-12-20t07:15:00+01:00", "2026-12-20 07:15:00.5Z"],
        .duration: ["P1D", "PT1H30M", "P1Y2M3DT4H5M6S", "P2W"],
        .uri: ["https://kai.dev", "http://example.com/a/b?c=d#e", "mailto:kai@example.com", "urn:isbn:0451450523",
               "file:///etc/hosts"],
        .uriReference: ["https://kai.dev", "/a/b", "../x?y", "#frag", ""],
        .uriTemplate: ["https://api.example.com/users/{id}", "/search{?q,lang}", "{+path}/here"],
        .url: ["https://kai.dev", "http://example.com/path?q=1", "ftp://files.example.org:2121/x"],
        .email: ["kai@example.com", "first.last+tag@mail.example.co.uk"],
        .hostname: ["example.com", "localhost", "a-b.c-d.e"],
        .ipv4: ["192.168.0.1", "255.255.255.255"],
        .ipv6: ["::1", "::", "2001:db8::1", "2001:0db8:0000:0000:0000:ff00:0042:8329", "1:2:3:4:5:6:7::"],
        .uuid: ["123e4567-e89b-12d3-a456-426614174000", "123E4567-E89B-12D3-A456-426614174000"],
        .jsonPointer: ["", "/a", "/a~1b/c~0d", "/ü"],
        .jsonPointerURIFragment: ["#", "#/a~1b/%20c"],
        .relativeJSONPointer: ["0", "1/a", "2#"],
    ]

    static let refused: [ToolStringFormat: [String]] = [
        .date: ["2026-02-29", "2026-13-01", "2026-04-31", "1900-02-29"],
        .dateTime: ["2026-12-20T07:15:00", "2026-12-20", "2026-12-20T25:00:00Z"],
        .time: ["07:15:00", "07:60:00Z"],
        .uri: ["kai.dev", "/a/b", ""],
        .url: ["kai.dev", "http://localhost"],
        .email: ["kai", ".a@b.c", "a.@b.c", "a..b@c.d"],
        .ipv4: ["256.1.1.1", "1.2.3"],
        .ipv6: ["1:2:3:4:5:6:7:8:9", "1::2::3"],
        .uuid: ["123e4567e89b12d3a456426614174000"],
    ]

    /// A bare host is no URI, and a `uri` spells no scheme that could hold it:
    /// its first letter is refused unless a listed scheme starts with it.
    @Test("a uri starts with a listed scheme, so a bare host cannot loop in it")
    func aURIStartsWithAListedScheme() {
        let uri = ToolStringFormat.uri.automaton
        #expect(uri.next(ToolStringFormatAutomaton.start, UInt8(ascii: "k")) == nil)
        #expect(uri.next(ToolStringFormatAutomaton.start, UInt8(ascii: "n")) == nil)
        #expect(uri.matches(Array("HTTPS://kai.dev".utf8)) && uri.matches(Array("urn:isbn:1".utf8)))
        #expect(!uri.matches(Array("custom-scheme:x".utf8)))
        #expect(CfworkerFormat.satisfied("custom-scheme:x", format: "uri") == true)
        #expect(ToolStringFormat.uriReference.automaton.matches(Array("kai.dev".utf8)))
    }

    @Test("everyday values are spelled; values OpenRouter refuses are not")
    func everydayValues() {
        for (format, values) in Self.spelled {
            for value in values { #expect(format.automaton.matches(Array(value.utf8)), "\(format.rawValue) \(value)") }
        }
        for (format, values) in Self.refused {
            for value in values {
                #expect(CfworkerFormat.satisfied(value, format: format.rawValue) == false, "\(value)")
                #expect(!format.automaton.matches(Array(value.utf8)), "\(format.rawValue) \(value)")
            }
        }
    }

    @Test("integer bounds are spelled exactly, canonically")
    func integerRanges() {
        for (minimum, maximum) in [(-20, 20), (0, 100), (1, 1), (-300, -7)] {
            Self.checkRange(minimum, maximum)
        }
    }

    static func checkRange(_ minimum: Int?, _ maximum: Int?) {
        let automaton = ToolStringFormatAutomaton.integers(minimum: minimum, maximum: maximum)
        #expect(Self.distances(automaton).allSatisfy { $0 != Int.max })
        for value in -1_200 ... 1_200 {
            let inside = (minimum.map { value >= $0 } ?? true) && (maximum.map { value <= $0 } ?? true)
            #expect(automaton.matches(Array(String(value).utf8)) == inside, "\(value) in \(minimum as Any)...\(maximum as Any)")
        }
        for spelling in ["013", "-0", "+5", "00", "1.0", "", "-"] {
            #expect(!automaton.matches(Array(spelling.utf8)), "\(spelling)")
        }
    }

    // MARK: - Compiling

    @Test func gemmaFixedWidthSuffixPreservesEveryTransition() throws {
        for (low, high) in [(0, 9), (1, 10), (10, 99), (-100, 0), (-999, -32), (101, 9834), (1, 999_999)] {
            let reference = ToolStringFormatAutomaton.integers(minimum: low, maximum: high)
            let gemma = ToolStringFormatAutomaton.gemmaIntegers(minimum: low, maximum: high)
            #expect(reference.accepting == gemma.accepting)
            #expect(reference.distances == gemma.distances)
            try #require(reference.stateCount == gemma.stateCount)
            for state in reference.transitions.indices {
                for byte in UInt8.min...UInt8.max {
                    #expect(reference.next(Int32(state), byte) == gemma.next(Int32(state), byte))
                }
            }
        }
    }

    static func compiled(_ property: MLXLMCommon.JSONValue, spells: Bool) throws -> ToolValueSchema {
        let tool = OpenAITool(function: .init(name: "f", parameters: .object([
            "type": .string("object"), "properties": .object(["v": property]), "required": .array([.string("v")]),
        ])))
        let compiled = try ToolConstraintSchemaCompiler.$spellsFormats.withValue(spells) {
            try ToolConstraintSchemaCompiler.compile(tools: [tool], mode: .required)
        }
        guard case .object(let properties, _, _) = compiled[0].parameters else { throw CancellationError() }
        return properties[0].schema
    }

    @Test("a string's format compiles to its automaton only where the grammars spell it")
    func theCompilerSpellsFormatsUnderTheGuard() throws {
        let dateTime: MLXLMCommon.JSONValue = .object(["type": .string("string"), "format": .string("date-time")])
        #expect(throws: ToolConstraintSchemaError.self) { try Self.compiled(dateTime, spells: false) }
        guard case .formatted(.dateTime, false) = try Self.compiled(dateTime, spells: true) else {
            Issue.record("date-time did not compile to its automaton")
            return
        }
        // A name OpenRouter's validator does not know asserts nothing there.
        let unknown: MLXLMCommon.JSONValue = .object(["type": .string("string"), "format": .string("phone")])
        guard case .string(nil, false) = try Self.compiled(unknown, spells: true) else {
            Issue.record("an unknown format is not a free string")
            return
        }
        // `regex` is asserted there and not spelled here.
        let regex: MLXLMCommon.JSONValue = .object(["type": .string("string"), "format": .string("regex")])
        #expect(throws: ToolConstraintSchemaError.self) { try Self.compiled(regex, spells: true) }
        // `format` asserts nothing on another type.
        let integer: MLXLMCommon.JSONValue = .object(["type": .string("integer"), "format": .string("int32")])
        guard case .integer(nil, false) = try Self.compiled(integer, spells: true) else {
            Issue.record("an integer's format is not ignored")
            return
        }
        // An integer's bounds compile to the integers they admit.
        let age: MLXLMCommon.JSONValue = .object(["type": .string("integer"), "minimum": .int(13)])
        guard case .boundedInteger(13, nil, false) = try Self.compiled(age, spells: true) else {
            Issue.record("minimum did not compile")
            return
        }
        let quantity: MLXLMCommon.JSONValue = .object([
            "type": .string("integer"), "exclusiveMinimum": .int(0), "maximum": .double(99.5),
        ])
        guard case .boundedInteger(1, 99, false) = try Self.compiled(quantity, spells: true) else {
            Issue.record("exclusiveMinimum and maximum did not compile")
            return
        }
        #expect(throws: ToolConstraintSchemaError.self) { try Self.compiled(age, spells: false) }
        let step: MLXLMCommon.JSONValue = .object(["type": .string("integer"), "minimum": .int(0), "multipleOf": .int(5)])
        #expect(throws: ToolConstraintSchemaError.self) { try Self.compiled(step, spells: true) }
        // Finite choices keep those the format admits.
        let choices: MLXLMCommon.JSONValue = .object([
            "type": .string("string"), "format": .string("date"),
            "enum": .array([.string("2026-12-20"), .string("tomorrow")]),
        ])
        guard case .string(["2026-12-20"]?, false) = try Self.compiled(choices, spells: true) else {
            Issue.record("an enum is not narrowed to its format")
            return
        }
        // Beside an assertion the subset cannot spell, the tool is widened
        // with its format kept.
        let tool = OpenAITool(function: .init(name: "f", parameters: .object([
            "type": .string("object"),
            "properties": .object(["v": .object([
                "type": .string("string"), "format": .string("email"), "maxLength": .int(80),
            ])]),
            "required": .array([.string("v")]),
        ])))
        let widened = try #require(ToolConstraintSchemaCompiler.$spellsFormats.withValue(true) {
            ForcedToolWiden.widenedTools([tool], mode: .required)
        })
        guard case .object(let properties, _, _) = widened[0].parameters,
              case .formatted(.email, _) = properties[0].schema else {
            Issue.record("the widened tool lost its format")
            return
        }
    }

    // MARK: - Grammars

    static let logTool = OpenAITool(function: .init(name: "log", description: "Log a workout", parameters: .object([
        "type": .string("object"),
        "properties": .object([
            "started_at": .object(["type": .string("string"), "format": .string("date-time")]),
            "minutes": .object(["type": .string("integer"), "minimum": .int(1)]),
            "note": .object(["type": .string("string")]),
        ]),
        "required": .array([.string("started_at")]),
        "additionalProperties": .bool(false),
    ])))

    @Test("Gemma byte scans preserve completion and speculative masks at every token")
    func scanParity() throws {
        let tools = try ToolConstraintSchemaCompiler.$spellsFormats.withValue(true) {
            try ToolConstraintSchemaCompiler.compile(tools: [Self.logTool], mode: .required)
        }
        let vocabulary = try GemmaTokenVocabulary(tokenizer: GemmaByteTokenizer(), stopTokenIDs: [GemmaByteTokenizer.eos])
        func build(_ fast: Bool) throws -> GemmaToolCallTokenConstraint {
            try ToolCallSchemaGuard.$enabled.withValue(fast) {
                try GemmaToolCallTokenConstraint(mode: .required, tools: tools, allowsParallel: false,
                    maxTokens: 256, vocabulary: vocabulary, masksEnabled: false, autoPlanning: true)
            }
        }
        let fast = try build(true), slow = try build(false)
        var a = fast.initialState, b = slow.initialState
        let tokens = GemmaByteTokenizer.tokens(
            #"<|tool_call>call:log{minutes:12,note:<|"|>café<|"|>,started_at:<|"|>2026-12-20T07:15:00Z<|"|>}<tool_call|>"#)
        for token in tokens + [GemmaByteTokenizer.eos] {
            #if DEBUG
            let count = fast.internedStateCountForTesting
            #endif
            #expect(fast.pureAllowedTokenIDs(state: a) == slow.unbudgetedAllowedTokenIDs(state: b))
            #if DEBUG
            #expect(fast.internedStateCountForTesting == count)
            #endif
            #expect(fast.shortestCompletionFirstToken(state: a) == slow.shortestCompletionFirstToken(state: b))
            a = try #require(fast.nextState(state: a, tokenID: token))
            b = try #require(slow.nextState(state: b, tokenID: token))
        }
        #expect(a == -1 && b == -1)
    }

    @Test("the Gemma 4 call grammar holds a date-time to its format under the guard")
    func gemmaCallsSpellTheFormat() throws {
        let typed = GemmaByteTokenizer.tokens(
            #"<|tool_call>call:log{started_at:<|"|>2026-12-20T07:15:00Z<|"|>}<tool_call|>"#)
        let untimed = GemmaByteTokenizer.tokens(
            #"<|tool_call>call:log{started_at:<|"|>2026-12-20T07:15:00<|"|>}<tool_call|>"#)
        let guarded = try ToolCallSchemaGuard.$enabled.withValue(true) {
            try GemmaGrammarTextTests.constraint(Self.logTool, on: true)
        }
        #expect(GemmaGrammarTextTests.accepts(guarded, typed))
        #expect(!GemmaGrammarTextTests.accepts(guarded, untimed))
        let minutes = { (value: String) in GemmaByteTokenizer.tokens(
            #"<|tool_call>call:log{minutes:"# + value + #",started_at:<|"|>2026-12-20T07:15:00Z<|"|>}<tool_call|>"#) }
        #expect(GemmaGrammarTextTests.accepts(guarded, minutes("45")))
        #expect(!GemmaGrammarTextTests.accepts(guarded, minutes("0")))
        // The rollback: the format is widened away, as before.
        let unguarded = try ToolCallSchemaGuard.$enabled.withValue(false) {
            try GemmaGrammarTextTests.constraint(Self.logTool, on: true)
        }
        #expect(GemmaGrammarTextTests.accepts(unguarded, untimed))
    }

    static let qwenTools = #"""
    [{"type":"function","function":{"name":"log","strict":true,"parameters":{"type":"object",
      "properties":{"at":{"type":"string","format":"date-time"},"age":{"type":"integer","nullable":true,"minimum":13},
                    "name":{"type":"string","nullable":true},"site":{"type":"string","format":"uri"}},
      "required":["at","age","name"],"additionalProperties":false}}}]
    """#

    @Test("the Qwen strict grammar holds a date-time to its format and integer bounds, and reads nullable as Draft 7 does")
    func qwenCallsSpellTheFormatAndDraft7Nullable() throws {
        typealias F = StrictToolFixture
        let body = F.body(tools: Self.qwenTools)
        let open = "<tool_call>\n<function=log>\n<parameter=at>\n"
        let constraint = try #require(try ToolCallSchemaGuard.$enabled.withValue(true) {
            try ToolCallSchemaGuard.$draft7NullableSetting.withValue(.types(["qwen3_5"])) { try F.constraint(body) }
        })
        #expect(F.allows("2026-12-20T07:15:00Z\n</parameter>\n", constraint, after: open))
        #expect(!F.allows("2026-12-20T07:15:00\n", constraint, after: open))
        #expect(!F.allows("tomorrow at seven\n", constraint, after: open))
        let age = open + "2026-12-20T07:15:00Z\n</parameter>\n<parameter=age>\n"
        #expect(F.allows("29\n</parameter>\n", constraint, after: age))
        #expect(!F.allows("null\n", constraint, after: age))
        #expect(!F.allows("9\n", constraint, after: age))
        let name = age + "29\n</parameter>\n<parameter=name>\n"
        #expect(F.allows("Kai\n</parameter>\n</function>\n</tool_call>", constraint, after: name))
        // Past its closing length a value takes only a shortest way to its end,
        // so a model repeating a byte the format loops on still closes it.
        let site = "<tool_call>\n<function=log>\n<parameter=site>\nhttps://example.com/"
        let path = String(repeating: "a", count: ToolStringFormatAutomaton.closingLength - 20)
        #expect(F.allows(path + "\n</parameter>\n", constraint, after: site))
        #expect(!F.allows(path + "a", constraint, after: site))
        #expect(!F.allows("null", constraint, after: "<tool_call>\n<function=log>\n<parameter=site>\n"))
        #expect(F.allows("https://example.com/a\n</parameter>\n", constraint,
                         after: "<tool_call>\n<function=log>\n<parameter=site>\n"))
        // Without the Draft 7 reading the OpenAPI null stays writable.
        let openAPI = try #require(try ToolCallSchemaGuard.$enabled.withValue(true) {
            try ToolCallSchemaGuard.$draft7NullableSetting.withValue(.types([])) { try F.constraint(body) }
        })
        #expect(F.allows("null\n</parameter>\n", openAPI, after: age))
        #expect(F.allows("null\n</parameter>\n", openAPI, after: age + "29\n</parameter>\n<parameter=name>\n"))
        // The rollback: a strict tool with a format is outside the subset again.
        #expect(try ToolCallSchemaGuard.$enabled.withValue(false) { try F.constraint(body) } == nil)
    }

    // MARK: - Counting

    @Test("a failing call is counted by the assertion it breaks, not one it merely carries")
    func theCauseIsTheBrokenAssertion() {
        let schema: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "age": .object(["type": .string("integer"), "minimum": .int(13), "nullable": .bool(true)]),
                "website": .object(["type": .string("string"), "format": .string("uri"), "nullable": .bool(true)]),
                "started_at": .object(["type": .string("string"), "format": .string("date-time")]),
                "distance_km": .object(["type": .array([.string("number"), .string("null")]), "minimum": .int(0)]),
            ]),
        ])
        func cause(_ arguments: [String: MLXLMCommon.JSONValue]) -> ToolCallSchemaGuard.Cause {
            ToolCallSchemaGuard.diagnose(.object(arguments), schema: schema, draft7: true)
        }
        #expect(cause(["age": .int(29), "website": .null]) == .nullable)
        #expect(cause(["distance_km": .int(5), "started_at": .string("2026-12-20T07:15:00")]) == .format)
        #expect(cause(["age": .int(9)]) == .bounds)
    }
}

// Each open bound builds an expensive 18-digit reference automaton. Give
// the CI planner independent suites; keep all samples and boundary checks.
struct ToolStringFormatLowerBoundTests {
    @Test func lowerBound() {
        ToolStringFormatTests.checkRange(13, nil)
        let wide = ToolStringFormatAutomaton.integers(minimum: 13, maximum: nil)
        #expect(wide.matches(Array("999999999999999999".utf8)))
        #expect(!wide.matches(Array("1000000000000000000".utf8)))
    }
}

struct ToolStringFormatUpperBoundTests {
    @Test func upperBound() { ToolStringFormatTests.checkRange(nil, -5) }
}

struct ToolStringFormatPositiveTests {
    @Test func positive() { ToolStringFormatTests.checkRange(1, nil) }
}

struct ToolStringFormatUnboundedTests {
    @Test func unbounded() { ToolStringFormatTests.checkRange(nil, nil) }
}

struct ToolStringFormatNullableTests {
    @Test func nullableInteger() {
        let nullable = ToolStringFormatAutomaton.integers(minimum: 13, maximum: nil, orNull: true)
        #expect(nullable.matches(Array("null".utf8)) && nullable.matches(Array("13".utf8)))
    }
}
