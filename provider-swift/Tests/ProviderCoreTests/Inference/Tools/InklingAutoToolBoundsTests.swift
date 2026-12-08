// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `InklingAutoToolBounds`: a bounded integer range is held as choices in the
/// grammar. A value out of the range can never be written and every value in
/// it can; the rule leaves every other schema as declared, and no argument is
/// rewritten (the prompt and the call check read the declaration as sent).
@Suite("Inkling 2 auto tool calls: integer ranges held as choices")
struct InklingAutoToolBoundsTests {
    typealias B = InklingAutoToolBounds
    typealias Value = MLXLMCommon.JSONValue

    static func fields(_ text: String) throws -> [String: Value] {
        guard case .object(let fields) = try JSONDecoder().decode(Value.self, from: Data(text.utf8)) else {
            throw CancellationError()
        }
        return fields
    }

    static func tool(_ parameters: String, name: String = "create_calendar_event") throws -> OpenAITool {
        try JSONDecoder().decode(OpenAITool.self, from: Data(
            #"{"type":"function","function":{"name":"\#(name)","parameters":\#(parameters)}}"#.utf8))
    }

    /// The calendar case from the tool-call corpus, as declared there.
    static let calendar = #"{"type":"object","properties":{"attendees":{"type":"array","items":{"type":"string"},"maxItems":10},"duration_minutes":{"type":"integer","minimum":5,"maximum":480},"reminder":{"type":"boolean"},"start":{"type":"string","description":"ISO 8601 start time"},"title":{"type":"string"}},"required":["title","start"]}"#

    /// The declaration's bytes, keys sorted: "as sent" compares by these.
    static func bytes(_ tool: OpenAITool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(tool)
    }

    static func at(_ value: Value?, _ path: [String]) -> Value? {
        var current = value
        for key in path {
            guard case .object(let fields)? = current else { return nil }
            current = fields[key]
        }
        return current
    }

    static func count(_ value: Value?) -> Int? {
        if case .array(let items)? = value { items.count } else { nil }
    }

    /// `text` is one complete value of the compiled schema, read byte by byte
    /// as the sampler's automaton reads it.
    static func admits(_ schema: ToolValueSchema, _ text: String) throws -> Bool {
        let grammar = try FlintJSONGrammar(schema: schema, forbidding: [], family: "test")
        var state = FlintJSONState(grammar: grammar)
        return text.utf8.allSatisfy { state.consume($0, grammar: grammar) } && state.isComplete(grammar)
    }

    static func ints(_ values: [Value]?) -> [Int?]? {
        values?.map { if case .int(let integer) = $0 { integer } else { nil } }
    }

    @Test func theSwitchIsOffUnlessAnOnWord() {
        #expect(B.environmentKey == "DARKBLOOM_INKLING_AUTO_TOOL_BOUNDS")
        for value in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingAutoToolWiden.isEnabled(value), "\(String(describing: value))")
        }
        #expect(B.maxChoices == 1024)
        #expect(ProviderOperationalMessage.inklingAutoGrammarBounded.rawValue
            == "Inkling auto tool calls held to integer ranges (bounds)")
    }

    /// Which bounds hold, and the integers they admit.
    @Test func theRangeIsTheIntegersTheBoundsAdmit() throws {
        let held: [(String, [Int?])] = [
            (#"{"type":"integer","minimum":5,"maximum":480}"#, Array(5...480)),
            (#"{"type":"integer","exclusiveMinimum":0,"exclusiveMaximum":4}"#, [1, 2, 3]),           // draft 6+
            (#"{"type":"integer","minimum":0,"exclusiveMinimum":true,"maximum":3,"exclusiveMaximum":true}"#, [1, 2]),  // draft 4
            (#"{"type":"integer","minimum":4.5,"maximum":7.5}"#, [5, 6, 7]),                         // decimals round inward
            (#"{"type":"integer","minimum":-3,"maximum":2}"#, [-3, -2, -1, 0, 1, 2]),                // negatives
            (#"{"type":"integer","minimum":1e1,"maximum":1.2e1}"#, [10, 11, 12]),                    // exponent forms
            (#"{"type":"integer","minimum":0,"maximum":1023}"#, Array(0...1023)),                    // exactly maxChoices
            (#"{"type":"integer","minimum":2,"exclusiveMinimum":3,"maximum":9,"exclusiveMaximum":6}"#, [4, 5]),  // the tighter of each
        ]
        for (schema, want) in held {
            #expect(Self.ints(B.choices(try Self.fields(schema))) == want, "\(schema)")
        }
        let nullable = try #require(B.choices(try Self.fields(#"{"type":["integer","null"],"minimum":1,"maximum":3}"#)))
        #expect(nullable == [.int(1), .int(2), .int(3), .null])
    }

    @Test func everyOtherSchemaIsLeftAsDeclared() throws {
        for schema in [
            #"{"type":"number","minimum":0,"maximum":1}"#,          // a number: decimals are not choices
            #"{"type":"integer","minimum":1}"#,                     // one-sided
            #"{"type":"integer","maximum":10}"#,
            #"{"type":"integer","minimum":0,"maximum":1024}"#,      // 1025 integers
            #"{"type":"integer","minimum":0,"maximum":10,"multipleOf":2}"#,
            #"{"type":"integer","minimum":0,"maximum":10,"enum":[1,2]}"#,
            #"{"type":"integer","minimum":0,"maximum":10,"const":3}"#,
            #"{"type":"integer","minimum":5,"maximum":4}"#,         // empty
            #"{"type":"integer","exclusiveMinimum":3,"exclusiveMaximum":4}"#,  // empty once exclusive
            #"{"type":["integer","string"],"minimum":0,"maximum":3}"#,
            #"{"type":"string","minLength":1,"maxLength":3}"#,
        ] {
            #expect(B.choices(try Self.fields(schema)) == nil, "\(schema)")
        }
        // A function with no bounded integer is not rewritten.
        #expect(B.rewritten(try Self.tool(#"{"type":"object","properties":{"n":{"type":"number","maximum":1}}}"#)) == nil)
    }

    /// The calendar tool: as declared it is outside the subset; with its range
    /// held it compiles exactly (nothing dropped) under this rule's enum limit,
    /// and only there: every other compile keeps the compiler's own 128. The
    /// split counts it bounded, not widened, and the declaration as sent is
    /// unchanged.
    @Test func theCalendarToolCompilesExactlyWithItsRangeHeld() throws {
        let declared = try Self.tool(Self.calendar)
        let sent = try Self.bytes(declared)
        #expect((try? ToolConstraintSchemaCompiler.compile(tools: [declared], mode: .auto)) == nil)
        let held = try #require(B.rewritten(declared))
        #expect((try? B.compiling { try ToolConstraintSchemaCompiler.compile(tools: [held], mode: .auto) }) != nil)
        #expect((try? ToolConstraintSchemaCompiler.compile(tools: [held], mode: .auto)) == nil)
        #expect(ToolConstraintSchemaCompiler.enumValuesLimit == ToolConstraintSchemaCompiler.maxEnumValues)
        let split = try #require(InklingAutoToolFreeArguments.split([declared], widens: true, freesArguments: true,
                                                                    bounds: true))
        #expect(split.bounded == 1 && split.widened == 0 && split.free.isEmpty)
        let without = try #require(InklingAutoToolFreeArguments.split([declared], widens: true, freesArguments: true))
        #expect(without.bounded == 0 && without.widened == 1)
        #expect(try Self.bytes(declared) == sent)
    }

    /// Values under `enum`, `const`, `default` and `examples` are data, never
    /// read as schemas; a property that happens to be NAMED one of them is a
    /// schema and is held.
    @Test func onlySchemasAreRead() throws {
        #expect(B.rewritten(try Self.tool(#"{"type":"object","properties":{"n":{"type":"string","default":{"type":"integer","minimum":1,"maximum":3},"examples":[{"type":"integer","minimum":1,"maximum":3}],"enum":["a"]}}}"#)) == nil)
        let named = try #require(B.rewritten(try Self.tool(#"{"type":"object","properties":{"default":{"type":"integer","minimum":1,"maximum":3}}}"#)))
        #expect(Self.count(Self.at(named.function.parameters, ["properties", "default", "enum"])) == 3)
    }

    /// Ranges inside `items`, `anyOf` and `$defs` are held; a `$ref` is left
    /// as written.
    @Test func nestedRangesAreHeld() throws {
        let nested = try #require(B.rewritten(try Self.tool(##"{"type":"object","properties":{"list":{"type":"array","items":{"type":"integer","minimum":0,"maximum":9}},"pick":{"anyOf":[{"type":"integer","minimum":1,"maximum":2},{"type":"string"}]},"ref":{"$ref":"#/$defs/d"}},"$defs":{"d":{"type":"integer","exclusiveMinimum":0,"exclusiveMaximum":5}}}"##)))
        let parameters = nested.function.parameters
        #expect(Self.count(Self.at(parameters, ["properties", "list", "items", "enum"])) == 10)
        guard case .array(let branches)? = Self.at(parameters, ["properties", "pick", "anyOf"]) else {
            Issue.record("anyOf is not a list"); return
        }
        #expect(Self.count(Self.at(branches.first, ["enum"])) == 2)
        #expect(Self.count(Self.at(parameters, ["$defs", "d", "enum"])) == 4)
        #expect(Self.at(parameters, ["properties", "ref", "$ref"]) == .string("#/$defs/d"))
    }

    /// A function that already lists an `enum` longer than the compiler's own
    /// limit is left as declared, so the larger limit admits only this rule's
    /// ranges.
    @Test func aLongDeclaredEnumLeavesTheFunctionAsDeclared() throws {
        let values = (0 ..< 129).map { "\"v\($0)\"" }.joined(separator: ",")
        let tool = try Self.tool(#"{"type":"object","properties":{"c":{"type":"string","enum":["# + values
            + #"]},"n":{"type":"integer","minimum":1,"maximum":3}}}"#)
        #expect(B.rewritten(tool) == nil)
    }

    /// A function the subset cannot spell even with its range held is widened
    /// from the held declaration, so its range stays held: counted bounded and
    /// widened.
    @Test func theWidenPathKeepsTheRangeHeld() throws {
        let declared = try Self.tool(#"{"type":"object","properties":{"code":{"type":"string","pattern":"^[A-Z]{3}$"},"duration_minutes":{"type":"integer","minimum":5,"maximum":480}},"required":["code","duration_minutes"]}"#)
        let split = try #require(InklingAutoToolFreeArguments.split([declared], widens: true, freesArguments: true,
                                                                    bounds: true))
        #expect(split.bounded == 1 && split.widened == 1 && split.free.isEmpty)
        let schema = try #require(split.compiled.first).parameters
        #expect(try Self.admits(schema, #"{"code":"any text","duration_minutes":480}"#))
        #expect(try !Self.admits(schema, #"{"code":"any text","duration_minutes":481}"#))
    }

    /// Held ranges that take the whole list past the grammar's limit (four
    /// ranges of 1024 sixteen-digit values) split it again as with the switch
    /// off: each widened, none bounded, the list still served.
    @Test func theListIsSplitAgainWithoutBoundsPastTheGrammarLimit() throws {
        let tools = try ["b1", "b2", "b3", "b4"].map {
            try Self.tool(#"{"type":"object","properties":{"id":{"type":"integer","minimum":1000000000000000,"maximum":1000000000001023}},"required":["id"]}"#, name: $0)
        }
        for tool in tools {
            let held = try #require(B.rewritten(tool))
            #expect((try? B.compiling { try ToolConstraintSchemaCompiler.compile(tools: [held], mode: .auto) }) != nil)
        }
        let split = try #require(InklingAutoToolFreeArguments.split(tools, widens: true, freesArguments: true,
                                                                    bounds: true))
        #expect(split.bounded == 0 && split.widened == 4 && split.compiled.count == 4)
    }

    /// Out of range impossible, in range reachable: the compiled grammar of
    /// the held calendar tool, read byte by byte as the sampler's automaton
    /// reads it.
    @Test func outOfRangeIsImpossibleAndInRangeReachable() throws {
        let held = try #require(B.rewritten(try Self.tool(Self.calendar)))
        let compiled = try B.compiling { try ToolConstraintSchemaCompiler.compile(tools: [held], mode: .auto) }
        let grammar = try FlintJSONGrammar(schema: try #require(compiled.first).parameters, forbidding: [], family: "test")
        func admits(_ text: String) -> Bool {
            var state = FlintJSONState(grammar: grammar)
            return text.utf8.allSatisfy { state.consume($0, grammar: grammar) } && state.isComplete(grammar)
        }
        func call(_ duration: String) -> String {
            #"{"title":"Review","start":"2026-12-09T10:00:00Z","duration_minutes":\#(duration)}"#
        }
        for duration in ["5", "6", "60", "479", "480"] {
            #expect(admits(call(duration)), "\(duration)")
        }
        for duration in ["4", "0", "-5", "481", "600", "4800", "480.0", "4.8e2", "5e0", "05", "+60", "1e3"] {
            #expect(!admits(call(duration)), "\(duration)")
        }
        #expect(admits(#"{"title":"Review","start":"2026-12-09T10:00:00Z"}"#))   // still optional
    }

    @Test func aBoundedRequestLogsOneFixedPublicNoticeLine() {
        let lines = BoundsLines()
        let logger = ProviderLogger(subsystem: "test", category: "inkling-auto-tool-grammar",
                                    sink: { level, visibility, text in lines.append(level, visibility, text) })
        InklingAutoToolGrammar.servedBounded(to: logger)
        let entries = lines.snapshot()
        #expect(entries.count == 1)
        #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
        #expect(entries.first?.text == ProviderOperationalMessage.inklingAutoGrammarBounded.text)
    }
}

/// The lines a test logger's sink received.
private final class BoundsLines: @unchecked Sendable {
    struct Entry {
        let level: ProviderLogLevel
        let visibility: ProviderLogVisibility
        let text: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func append(_ level: ProviderLogLevel, _ visibility: ProviderLogVisibility, _ text: String) {
        lock.lock(); defer { lock.unlock() }
        entries.append(Entry(level: level, visibility: visibility, text: text))
    }

    func snapshot() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }
}
