// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// F31 joint fuzz (parent 10:15Z): the real call grammar
/// (`QwenStrictToolConstraint`) against the real call parser (the SDK's
/// `.qwen35` reader behind `ToolStreamPreparation`), with
/// `DARKBLOOM_QWEN_VALUE_CLOSE` on at both ends and off at both ends.
///
/// Random strict schemas (text, JSON-typed and enum parameters, required and
/// optional) get whole call frames written byte by byte through the grammar:
/// planned values full of `</parameter>` followed by text, whitespace runs,
/// broken-off tags, non-ASCII and VT/FF separators and the limitation case
/// (`</parameter>` + whitespace + `<parameter=` of an unused parameter), with
/// random draws from the bytes the grammar admits at that point. A frame
/// counts only when every byte was admitted and the grammar lets the answer
/// end right after it.
///
/// Every admitted frame must parse, complete and (one in eight) streamed, to
/// exactly the arguments its bytes hold by the rule, read by this file's own
/// reader (`Oracle`), which shares no code with the SDK's scanner or the
/// grammar: one call, no failure, no visible text, schema-valid. Where the
/// frame holds no in-value close the rule would take (the limitation), that
/// is also exactly what the sampler planned.
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback):
// its streamed reader reads calls as generated; `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("F31: every frame the grammar admits is the call the parser reads", .toolCallSchemaGuardOff)
struct QwenValueCloseJointFuzzTests {
    private typealias F = StrictToolFixture

    static let seed: UInt64 = 0xF31_2026

    /// Deterministic source for the fuzz (SplitMix64).
    struct Random: RandomNumberGenerator {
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
    /// Admitted frames each setting must reach, and the attempts allowed for it.
    static let targets: [Bool: (frames: Int, attempts: Int)] = [true: (8_000, 40_000), false: (2_000, 20_000)]

    // MARK: - Schemas

    enum Kind: CaseIterable {
        case text, integer, number, boolean, enumeration, object, array

        var schema: String {
            switch self {
            case .text: #"{"type":"string"}"#
            case .integer: #"{"type":"integer"}"#
            case .number: #"{"type":"number"}"#
            case .boolean: #"{"type":"boolean"}"#
            case .enumeration: #"{"type":"string","enum":["celsius","fahrenheit"]}"#
            case .object:
                #"{"type":"object","properties":{"k":{"type":"string"}},"required":["k"],"additionalProperties":false}"#
            case .array: #"{"type":"array","items":{"type":"integer"}}"#
            }
        }

        /// Read as text by the parser (no JSON).
        var isText: Bool { self == .text || self == .enumeration }
    }

    struct Parameter {
        let name: String
        let kind: Kind
        let required: Bool
    }

    struct Tool {
        let name: String
        let parameters: [Parameter]

        var json: String {
            let properties = parameters.map { "\"\($0.name)\":\($0.kind.schema)" }.joined(separator: ",")
            let required = parameters.filter(\.required).map { "\"\($0.name)\"" }.joined(separator: ",")
            return #"[{"type":"function","function":{"name":"\#(name)","strict":true,"parameters":{"type":"object","#
                + #""properties":{\#(properties)},"required":[\#(required)],"additionalProperties":false}}}]"#
        }

        func kind(of name: String) -> Kind? { parameters.first { $0.name == name }?.kind }
    }

    static let names = ["note", "ticket_id", "tag", "body", "count", "ratio", "flag", "unit", "meta", "items", "q"]

    static func randomTool(_ random: inout Random) -> Tool {
        let count = Int.random(in: 1...4, using: &random)
        let chosen = names.shuffled(using: &random).prefix(count)
        let parameters = chosen.map { name in
            let kind: Kind = Int.random(in: 0..<2, using: &random) == 0
                ? .text : Kind.allCases.randomElement(using: &random)!
            return Parameter(name: name, kind: kind, required: Int.random(in: 0..<5, using: &random) < 3)
        }
        return Tool(name: ["add_note", "f", "record_text"].randomElement(using: &random)!, parameters: parameters)
    }

    // MARK: - Values

    static let textPieces = [
        "hello", "a b", "Rome", " ", "\n", "\t", "\r\n", "  ", "x=1", "<b>bold</b>", "é", "雪", "🙂", "\"q\"",
        "{\"j\": 1}", "<", ">", "/", "=", "</par", "<parameter", "<parameterX", "</function", "</functions>",
        "\u{00A0}", "\u{0B}", "\u{0C}", "line\nline", "\\n",
    ]
    /// What follows an in-value `</parameter>` that the rule reads as value text.
    static let closeTails = [
        " to close a parameter", "\nmore", "x", "<b>", "</footnote>", "\u{0B}<parameter=", "\u{0C}</function>",
        "\u{00A0}<parameter=", " </par", "\n<parameterX", "\n</p", "</parameter>x", "\t\t<pizza>", " =",
    ]
    /// Drawn from what the grammar admits at that point, byte by byte.
    static let drawPieces = [
        "</parameter>", "</par", "ameter>", "<parameter=", "</function>", "</func", "<", ">", "=", "/", " ", "\n",
        "\t", "\r", "\u{0B}", "\u{0C}", "\u{00A0}", "x", "</tool_call>", "<tool_call>", "<think>", "<|im_end|>",
    ]
    static let separators = ["\n", "", " ", "\n\n", "\t\r\n", "\r\n", " \n "]
    /// Values every grammar must admit in the template's frame, with the
    /// switch on (all) and off (the plain ones).
    static let mustAdmitOn = [
        "use </parameter> to close a parameter", "see </parameter>", "a</parameter></parameter>", "x</parameter>\nmore",
        "</parameter>", "line\n</parameter>",
    ]
    static let mustAdmitPlain = ["hello", "a b", "Rome 2027"]

    static func randomText(_ random: inout Random, unused: [String]) -> (text: String, limitation: Bool) {
        var text = ""
        var limitation = false
        for _ in 0..<Int.random(in: 0...5, using: &random) {
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<4:
                text += "</parameter>" + closeTails.randomElement(using: &random)!
            case 4 where !unused.isEmpty && Int.random(in: 0..<3, using: &random) == 0:
                // The limitation: an in-value tag before an unused parameter's opening.
                text += "</parameter>" + separators.randomElement(using: &random)! + "<parameter="
                    + unused.randomElement(using: &random)! + ">"
                limitation = true
            default:
                text += textPieces.randomElement(using: &random)!
            }
        }
        return (text, limitation)
    }

    /// A plain value of `kind` every grammar admits.
    static func plainValue(_ kind: Kind) -> String {
        switch kind {
        case .text: "hello"
        case .integer: "42"
        case .number: "1.5"
        case .boolean: "true"
        case .enumeration: "celsius"
        case .object: #"{"k": "v"}"#
        case .array: "[1, 2]"
        }
    }

    static func randomValue(_ kind: Kind, _ random: inout Random) -> String {
        switch kind {
        case .text: return ""
        case .integer: return String(Int.random(in: -999...99_999, using: &random))
        case .number: return ["1.5", "-2", "0", "3.25", "1e3", "-0.5"].randomElement(using: &random)!
        case .boolean: return Bool.random(using: &random) ? "true" : "false"
        case .enumeration: return ["celsius", "fahrenheit"].randomElement(using: &random)!
        case .object:
            return [#"{"k": "v"}"#, #"{"k": "a b"}"#, #"{"k":"x"}"#, #"{"k": "x </parameter> y"}"#]
                .randomElement(using: &random)!
        case .array: return ["[1, 2]", "[]", "[3]"].randomElement(using: &random)!
        }
    }

    // MARK: - Writing a frame through the grammar

    /// One frame being written: its bytes, the grammar state after them, and
    /// for each value the byte range the sampler meant (between `>` and the
    /// planned `</parameter>`).
    struct Writer {
        let grammar: QwenStrictToolConstraint
        var state: Int
        var bytes: [UInt8] = []
        var refused = false
        var released = false

        init(_ grammar: QwenStrictToolConstraint) {
            self.grammar = grammar
            state = grammar.initialState
        }

        /// Writes `text` while the grammar admits it; false at the first refused byte.
        @discardableResult
        mutating func write(_ text: String) -> Bool {
            for byte in text.utf8 where !refused {
                guard let next = grammar.nextState(state: state, tokenID: Int(byte)) else {
                    refused = true
                    break
                }
                if next == QwenStrictToolConstraint.releasedState { released = true }
                state = next
                bytes.append(byte)
            }
            return !refused
        }

        /// Draws pieces, keeping each piece's bytes only up to the first the grammar refuses.
        mutating func draw(_ count: Int, _ random: inout Random) {
            for _ in 0..<count {
                for byte in QwenValueCloseJointFuzzTests.drawPieces.randomElement(using: &random)!.utf8 {
                    guard let next = grammar.nextState(state: state, tokenID: Int(byte)) else { break }
                    if next == QwenStrictToolConstraint.releasedState { released = true }
                    state = next
                    bytes.append(byte)
                }
            }
        }

        /// The grammar lets the answer end here: the frame closed.
        var closed: Bool { !refused && grammar.nextState(state: state, tokenID: F.imEnd) == -1 }
    }

    struct Planned {
        var values: [(name: String, range: Range<Int>)] = []
        var limitation = false
    }

    /// Writes one frame for `tool`; nil once the grammar refuses a planned byte.
    static func writeFrame(_ tool: Tool, _ grammar: QwenStrictToolConstraint, _ random: inout Random,
                           draws: Bool) -> (bytes: [UInt8], planned: Planned)? {
        var writer = Writer(grammar)
        var planned = Planned()
        let optional = tool.parameters.filter { !$0.required }.filter { _ in Bool.random(using: &random) }
        let given = (tool.parameters.filter(\.required) + optional).shuffled(using: &random)
        var unused = tool.parameters.map(\.name).filter { name in !given.contains { $0.name == name } }
        let template = Int.random(in: 0..<10, using: &random) < 7
        writer.write("<tool_call>\n<function=\(tool.name)>" + (template ? "\n" : separators.randomElement(using: &random)!))
        for parameter in given {
            let (lead, trail) = template ? ("\n", "\n") : Bool.random(using: &random) ? ("", "") : ("\n", "")
            guard writer.write("<parameter=\(parameter.name)>" + lead) else { return nil }
            let start = writer.bytes.count - lead.utf8.count
            if parameter.kind == .text {
                let (text, limitation) = randomText(&random, unused: unused)
                planned.limitation = planned.limitation || limitation
                if limitation { unused = [] }  // the split took one; keep the plan simple
                let cut = text.index(text.startIndex, offsetBy: Int.random(in: 0...text.count, using: &random))
                guard writer.write(String(text[..<cut])) else { return nil }
                if draws, Int.random(in: 0..<3, using: &random) == 0 {
                    writer.draw(Int.random(in: 1...4, using: &random), &random)
                }
                guard writer.write(String(text[cut...])) else { return nil }
            } else {
                guard writer.write(randomValue(parameter.kind, &random)) else { return nil }
            }
            guard writer.write(trail) else { return nil }
            planned.values.append((parameter.name, start..<writer.bytes.count))
            guard writer.write("</parameter>" + (template ? "\n" : separators.randomElement(using: &random)!)) else {
                return nil
            }
        }
        guard writer.write("</function>\n</tool_call>"), writer.closed, !writer.released else { return nil }
        return (writer.bytes, planned)
    }

    // MARK: - The oracle

    /// The rule, read from the frame's bytes with no code shared with the SDK
    /// or the grammar: a value ends at the first `</parameter>` followed by
    /// [ \t\n\r]* and `<parameter=` or `</function>` (off: the first
    /// `</parameter>`); one framing LF is trimmed at each end.
    enum Oracle {
        static let callOpen = Array("<tool_call>".utf8), functionOpen = Array("<function=".utf8)
        static let functionClose = Array("</function>".utf8), parameterOpen = Array("<parameter=".utf8)
        static let parameterClose = Array("</parameter>".utf8)

        static func isSeparator(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

        static func starts(_ bytes: [UInt8], _ literal: [UInt8], at index: Int) -> Bool {
            index + literal.count <= bytes.count && Array(bytes[index..<(index + literal.count)]) == literal
        }

        /// The close a value starting at `start` ends at.
        static func close(_ bytes: [UInt8], from start: Int, valueClose: Bool) -> Int? {
            var index = start
            while index + parameterClose.count <= bytes.count {
                if starts(bytes, parameterClose, at: index) {
                    guard valueClose else { return index }
                    var after = index + parameterClose.count
                    while after < bytes.count, isSeparator(bytes[after]) { after += 1 }
                    if starts(bytes, parameterOpen, at: after) || starts(bytes, functionClose, at: after) {
                        return index
                    }
                }
                index += 1
            }
            return nil
        }

        static func trimmed(_ raw: ArraySlice<UInt8>) -> [UInt8] {
            var raw = raw
            if raw.first == 0x0A { raw = raw.dropFirst() }
            if raw.last == 0x0A { raw = raw.dropLast() }
            return Array(raw)
        }

        /// The call's name and its parameters' values, in order; nil when the frame is not one call.
        static func read(_ bytes: [UInt8], valueClose: Bool) -> (name: String, values: [(String, [UInt8])])? {
            var index = 0
            func skip() { while index < bytes.count, isSeparator(bytes[index]) { index += 1 } }
            guard starts(bytes, callOpen, at: 0) else { return nil }
            index = callOpen.count
            skip()
            guard starts(bytes, functionOpen, at: index),
                  let nameEnd = bytes[index...].firstIndex(of: UInt8(ascii: ">")) else { return nil }
            let name = String(decoding: bytes[(index + functionOpen.count)..<nameEnd], as: UTF8.self)
            index = nameEnd + 1
            var values: [(String, [UInt8])] = []
            while true {
                skip()
                if starts(bytes, functionClose, at: index) { break }
                guard starts(bytes, parameterOpen, at: index),
                      let keyEnd = bytes[index...].firstIndex(of: UInt8(ascii: ">")),
                      let end = close(bytes, from: keyEnd + 1, valueClose: valueClose) else { return nil }
                values.append((String(decoding: bytes[(index + parameterOpen.count)..<keyEnd], as: UTF8.self),
                               trimmed(bytes[(keyEnd + 1)..<end])))
                index = end + parameterClose.count
            }
            return (name, values)
        }
    }

    // MARK: - Comparing a parsed argument with the bytes

    static func foundation(_ value: MLXLMCommon.JSONValue) -> NSObject? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? NSObject
    }

    /// Whether `parsed` is the value `bytes` hold for a parameter of `kind`.
    static func matches(_ parsed: MLXLMCommon.JSONValue?, _ bytes: [UInt8], kind: Kind) -> Bool {
        guard let parsed else { return false }
        if kind.isText {
            guard case .string(let text) = parsed else { return false }
            return Array(text.utf8) == bytes
        }
        guard let expected = try? JSONSerialization.jsonObject(with: Data(bytes), options: .fragmentsAllowed)
                as? NSObject, let actual = foundation(parsed) else { return false }
        return expected.isEqual(actual)
    }

    // MARK: - The fuzz

    static func vocabulary() throws -> JSONAnswerVocabulary { try QwenValueCloseTests.vocabulary() }

    static func grammar(_ tool: Tool, valueClose: Bool, vocabulary: JSONAnswerVocabulary) throws
        -> QwenStrictToolConstraint {
        let (_, prepared) = try F.prepared(F.body(tools: tool.json))
        let schema = try QwenStrictToolSchema(declared: try #require(prepared.declaredTools),
            rendered: try #require(prepared.tools), forbidding: QwenStrictToolGrammar.forbiddenMarkers,
            family: QwenStrictToolGrammar.profile.family)
        return try QwenStrictToolConstraint(schema: schema, vocabulary: vocabulary,
            forbidding: QwenStrictToolGrammar.forbiddenMarkers, startsInReasoning: false,
            closesValuesInContext: valueClose, maxTokens: 4096)
    }

    /// The calls the production path reads from `content` in random chunks,
    /// with its visible text and parse failures.
    static func parse(_ content: String, _ body: String, _ random: inout Random) throws
        -> (calls: [ToolCall], text: String, failures: Int) {
        let (request, prepared) = try F.prepared(body)
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "qwen3_5", streamToolCalls: false))
        let scalars = Array(content.unicodeScalars)
        var text = ""
        var start = 0
        while start < scalars.count {
            let end = min(scalars.count, start + Int.random(in: 1...40, using: &random))
            text += handler.processChunk(String(String.UnicodeScalarView(scalars[start..<end]))) ?? ""
            start = end
        }
        let calls = handler.finish()
        text += handler.takeResidualText() ?? ""
        try ToolConstraintValidation.validate(calls, prepared: prepared)
        return (calls, text, handler.parseFailureCount)
    }

    /// Checks one admitted frame against the oracle, the plan and both
    /// readers; returns whether the rule closed a value before its planned
    /// close (the limitation). `exact`: it must not.
    @discardableResult
    static func check(_ bytes: [UInt8], _ planned: Planned, _ tool: Tool, valueClose: Bool,
                      streamed: Bool, exact: Bool = false, _ random: inout Random) throws -> Bool {
        let content = String(decoding: bytes, as: UTF8.self)
        let label = "\(valueClose ? "on" : "off") \(content.debugDescription)"
        let read = try #require(Oracle.read(bytes, valueClose: valueClose), "the oracle reads one call: \(label)")
        #expect(read.name == tool.name, "\(label)")
        #expect(Set(read.values.map(\.0)).count == read.values.count, "no repeated key: \(label)")
        for (name, _) in read.values { #expect(tool.kind(of: name) != nil, "declared: \(label)") }

        // Unless the rule closes a value before its planned close (the
        // limitation), the bytes hold exactly what the sampler planned.
        let limitation = planned.values.contains { value in
            (Oracle.close(bytes, from: value.range.lowerBound, valueClose: valueClose) ?? .max)
                < value.range.upperBound
        }
        #expect(!exact || !limitation, "read as written: \(label)")
        if !limitation {
            let plannedValues = planned.values.map { ($0.name, Oracle.trimmed(bytes[$0.range])) }
            #expect(plannedValues.map(\.0) == read.values.map(\.0), "\(label)")
            #expect(zip(plannedValues, read.values).allSatisfy { $0.1 == $1.1 }, "the planned values: \(label)")
        }

        let body = F.body(tools: tool.json)
        let complete = try parse(content, body, &random)
        #expect(complete.failures == 0, "\(label)")
        let visible = complete.text.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(visible.isEmpty, "no visible text: \(complete.text.debugDescription) \(label)")
        var readers = [("complete", complete.calls)]
        if streamed {
            readers.append(("streamed", try F.streamedCalls(content, body, chunking: Int.random(in: 1...13, using: &random))))
        }
        for (reader, calls) in readers {
            #expect(calls.count == 1, "\(reader): \(label)")
            guard let call = calls.first else { continue }
            #expect(call.function.name == tool.name, "\(reader): \(label)")
            let arguments = call.function.arguments
            #expect(arguments.count == read.values.count, "\(reader): \(arguments) \(label)")
            for (name, value) in read.values {
                let kind = try #require(tool.kind(of: name))
                let expected = String(decoding: value, as: UTF8.self).debugDescription
                #expect(matches(arguments[name], value, kind: kind),
                        "\(reader) \(name): \(String(describing: arguments[name])) vs \(expected) \(label)")
            }
        }
        return limitation
    }

    @Test(arguments: [true, false])
    func everyAdmittedFrameParsesToTheArgumentsItsBytesHold(valueClose: Bool) throws {
        let vocabulary = try Self.vocabulary()
        let (frames, attempts) = try #require(Self.targets[valueClose])
        var random = Random(seed: Self.seed &+ (valueClose ? 0 : 1))
        var admitted = 0, refused = 0, limitations = 0, tried = 0
        try QwenXMLValueClose.$override.withValue(valueClose) {
            while admitted < frames, tried < attempts {
                let tool = Self.randomTool(&random)
                var grammar = try Self.grammar(tool, valueClose: valueClose, vocabulary: vocabulary)

                // The template's frame with plain values (and, on, the F31
                // values) is always admitted, and reads as written.
                let texts = valueClose ? Self.mustAdmitOn + Self.mustAdmitPlain : Self.mustAdmitPlain
                var plain = "<tool_call>\n<function=\(tool.name)>\n"
                var planned = Planned()
                for parameter in tool.parameters {
                    let value = parameter.kind == .text
                        ? texts.randomElement(using: &random)! : Self.plainValue(parameter.kind)
                    plain += "<parameter=\(parameter.name)>"
                    let start = plain.utf8.count
                    plain += "\n\(value)\n"
                    planned.values.append((parameter.name, start..<plain.utf8.count))
                    plain += "</parameter>\n"
                }
                plain += "</function>\n</tool_call>"
                var writer = Writer(grammar)
                writer.write(plain)
                #expect(writer.closed && !writer.released, "admitted: \(plain.debugDescription)")
                if writer.closed {
                    try Self.check(writer.bytes, planned, tool, valueClose: valueClose, streamed: true, exact: true,
                                   &random)
                }

                for _ in 0..<50 where admitted < frames && tried < attempts {
                    tried += 1
                    if grammar.cachedStateCount > 16_000 {
                        grammar = try Self.grammar(tool, valueClose: valueClose, vocabulary: vocabulary)
                    }
                    guard let (bytes, planned) = Self.writeFrame(tool, grammar, &random, draws: tried % 2 == 0) else {
                        refused += 1
                        continue
                    }
                    admitted += 1
                    if try Self.check(bytes, planned, tool, valueClose: valueClose, streamed: admitted % 8 == 0,
                                      &random) {
                        limitations += 1
                    }
                    // The masks agree with the transitions on a sample of the states the frame passed.
                    if admitted % 64 == 0 {
                        var state = grammar.initialState
                        for (step, byte) in bytes.enumerated() {
                            if step % 17 == 0 {
                                #expect(QwenStrictToolWholeAnswerTests.maskMatchesSimulation(grammar, vocabulary, state: state))
                            }
                            state = try #require(grammar.nextState(state: state, tokenID: Int(byte)))
                        }
                    }
                }
            }
        }
        print("F31 joint fuzz \(valueClose ? "on" : "off"): \(admitted) frames admitted and checked, \(refused) refused, "
              + "\(limitations) closed a value early (the limitation), \(tried) tried")
        #expect(admitted == frames, "admitted \(admitted) of \(frames) within \(attempts) attempts")
        #expect(!valueClose || limitations > 0, "the limitation was sampled")
    }
}

