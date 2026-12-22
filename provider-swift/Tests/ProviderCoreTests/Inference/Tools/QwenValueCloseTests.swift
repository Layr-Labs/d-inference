// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// F31: a string argument holding `</parameter>` (QUAL's add_note, `use
/// </parameter> to close a parameter`). The call parser reads a Qwen XML
/// value up to the first `</parameter>` followed by ASCII whitespace (space,
/// tab, LF, CR; any count, none included) and then `<parameter=` or
/// `</function>` (`QwenXMLValueClose`, `DARKBLOOM_QWEN_VALUE_CLOSE`); any
/// other `</parameter>` is value text. The call grammar
/// (`QwenStrictToolConstraint`) and the call end guard (`QwenCallEndGuard`)
/// read a value the same way, so a grammar-held value is the one the parser
/// returns. Before, the grammar closed a text value at its first
/// `</parameter>` and the parser returned `use ` (valid but wrong).
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback):
// its streamed reader reads calls as generated; `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Qwen XML values may hold </parameter>", .toolCallSchemaGuardOff)
struct QwenValueCloseTests {
    private typealias F = StrictToolFixture

    static let noteTool = #"""
    [{"type":"function","function":{"name":"add_note","strict":true,"parameters":{"type":"object",
      "properties":{"note":{"type":"string"},"ticket_id":{"type":"string"},"tag":{"type":"string"}},
      "required":["note","ticket_id"],"additionalProperties":false}}}]
    """#
    static let call = "<tool_call>\n<function=add_note>\n"
    static let noteOpen = call + "<parameter=note>\n"
    static let ticket = "<parameter=ticket_id>\nT-7\n</parameter>\n"
    static let end = "</function>\n</tool_call>"
    /// QUAL's repro, as the model wrote it: the template's frame around a value holding the tag.
    static let reproNote = "use </parameter> to close a parameter"
    static let repro = noteOpen + reproNote + "\n</parameter>\n" + ticket + end

    /// The note's value `value`, then the ticket, as the template frames them.
    static func frame(note value: String) -> String { noteOpen + value + "\n</parameter>\n" + ticket + end }

    static let multiBytePieces: [String] = [
        "</parameter>", "</parameter>\n", "\n</parameter>\n", "</parameter>\n<parameter=", "=", "=tag", "=ticket_id>",
        "<parameter=", "\n<parameter=ticket_id>\n", " to", "</function>", "</function>\n</tool_call>",
        "\n</tool_call>", "</par", "ameter>", "\u{0B}", "\u{00A0}", "<pizza>", "T-7", "ticket_id", "tag", ">\n",
        "</", "<", "\n<", "</func", "tion>", "<tool_call>", "</tool_call>",
    ]

    /// Byte pieces, the pieces above and the pinned markers: the production
    /// machine on a CPU-only vocabulary (`QwenStrictToolWholeAnswerTests`).
    static func vocabulary() throws -> JSONAnswerVocabulary {
        let profile = QwenStrictToolGrammar.profile
        var pieces = [[UInt8]](repeating: [], count: profile.vocabularySize)
        for byte in 0..<256 { pieces[byte] = [UInt8(byte)] }
        for (offset, text) in multiBytePieces.enumerated() { pieces[300 + offset] = Array(text.utf8) }
        for token in profile.pieceTokens + profile.answerEOS { pieces[token.id] = Array(token.spelling.utf8) }
        return try JSONAnswerVocabulary(pieces: pieces, profile: profile, stopTokenIDs: F.stops)
    }

    static func grammar(valueClose: Bool, choice: String? = nil, requiresCall: Bool = false,
                        vocabulary: JSONAnswerVocabulary? = nil) throws -> QwenStrictToolConstraint {
        let (_, prepared) = try F.prepared(F.body(tools: noteTool, choice: choice))
        let schema = try QwenStrictToolSchema(declared: try #require(prepared.declaredTools),
            rendered: try #require(prepared.tools), forbidding: QwenStrictToolGrammar.forbiddenMarkers,
            family: QwenStrictToolGrammar.profile.family)
        return try QwenStrictToolConstraint(schema: schema, vocabulary: vocabulary ?? Self.vocabulary(),
            forbidding: QwenStrictToolGrammar.forbiddenMarkers, startsInReasoning: false,
            requiresCall: requiresCall, closesValuesInContext: valueClose, maxTokens: 4096)
    }

    /// The note and ticket the production parser reads from `content` (checked as `strict` calls are).
    static func parsed(_ content: String) throws -> (note: MLXLMCommon.JSONValue?, ticket: MLXLMCommon.JSONValue?) {
        let (request, prepared) = try F.prepared(F.body(tools: noteTool))
        let calls = try F.calls(content, request, prepared)
        let call = try #require(calls.first)
        #expect(calls.count == 1 && call.function.name == "add_note")
        return (call.function.arguments["note"], call.function.arguments["ticket_id"])
    }

    // MARK: - The grammar

    @Test func qualsReproIsHeldWholeAndParsesToItsNote() throws {
        let grammar = try Self.grammar(valueClose: true)
        let end = try #require(F.walk(Self.repro, grammar))
        #expect(grammar.nextState(state: end, tokenID: F.imEnd) == -1, "the call closed")
        let (note, ticket) = try Self.parsed(Self.repro)
        #expect(note == .string(Self.reproNote))
        #expect(ticket == .string("T-7"))
        let streamed = try F.streamedCalls(Self.repro, F.body(tools: Self.noteTool))
        #expect(streamed.map { $0.function.arguments["note"] } == [.string(Self.reproNote)])
    }

    /// Off, as before: the first `</parameter>` closes the value and the model
    /// must open the next key, so the note the parser returns is `use `.
    @Test func switchedOffTheFirstTagClosesTheValue() throws {
        let grammar = try Self.grammar(valueClose: false)
        #expect(!F.allows(" to", grammar, after: Self.noteOpen + "use </parameter>"))
        let truncated = Self.noteOpen + "use </parameter>\n" + Self.ticket + Self.end
        #expect(F.walk(truncated, grammar) != nil)
        #expect(try Self.parsed(truncated).note == .string("use "))
    }

    /// `</parameter>`, any ASCII whitespace (none included), then `<parameter=`
    /// or `</function>`: the parser's close, so the grammar's too.
    @Test(arguments: ["", "\n", " ", "\r\n", "\t \n"])
    func theTagClosesBeforeEitherContinuation(whitespace: String) throws {
        let grammar = try Self.grammar(valueClose: true)
        let content = Self.noteOpen + "hi\n</parameter>" + whitespace + "<parameter=ticket_id>\nT-7\n</parameter>"
            + whitespace + Self.end
        #expect(F.walk(content, grammar) != nil, "\(whitespace.debugDescription)")
        let (note, ticket) = try Self.parsed(content)
        #expect(note == .string("hi") && ticket == .string("T-7"), "\(whitespace.debugDescription)")
    }

    /// After the close the key is held: a declared one not yet given, and
    /// `</function>` only once the required ones are in.
    @Test func theCloseHoldsTheNextKeyAndTheRequiredParameters() throws {
        let grammar = try Self.grammar(valueClose: true)
        let closed = Self.noteOpen + "hi\n</parameter>\n"
        #expect(!F.allows("<parameter=note>", grammar, after: closed), "given already")
        #expect(!F.allows("<parameter=nope>", grammar, after: closed), "undeclared")
        #expect(!F.allows("</function>", grammar, after: closed), "ticket_id is required")
        #expect(F.allows("<parameter=tag>\nx\n</parameter>\n" + Self.ticket + Self.end, grammar, after: closed))
        // Every parameter given: no further key, so the tag cannot be read as a close there.
        let all = closed + Self.ticket + "<parameter=tag>\nx"
        #expect(!F.allows("</parameter>\n<parameter=", grammar, after: all))
        #expect(F.allows("</parameter>\n" + Self.end, grammar, after: all))
    }

    /// Any other byte after `</parameter>` leaves it value text, VT, FF and a
    /// non-ASCII space included; the turn and call markers are still refused.
    @Test(arguments: [" to close a parameter", "\nmore text", "\n<pizza>", "\n</footnote>", "\u{0B}<parameter=tag>",
                      "\u{0C}</function>", "\u{00A0}<parameter=tag>", "</parameter>", " </par", "\n<parameterX"])
    func anInValueTagBeforeOtherTextIsValueText(tail: String) throws {
        let grammar = try Self.grammar(valueClose: true)
        let value = "x</parameter>" + tail
        #expect(F.walk(Self.frame(note: value), grammar) != nil, "\(tail.debugDescription)")
        #expect(try Self.parsed(Self.frame(note: value)).note == .string(value), "\(tail.debugDescription)")
    }

    @Test func markersAfterAnInValueTagAreStillRefused() throws {
        let grammar = try Self.grammar(valueClose: true)
        for tail in ["\n</tool_call>", " <tool_call>", "\n<|im_end|>", "</think>"] {
            #expect(!F.allows("x</parameter>" + tail, grammar, after: Self.noteOpen), "\(tail.debugDescription)")
        }
    }

    /// A value whose text ends in the tag, right before the real close.
    @Test(arguments: ["see </parameter>", "line\n</parameter>", "</parameter>", "a</parameter></parameter>"])
    func aValueEndingInTheTagBeforeTheRealClose(value: String) throws {
        let grammar = try Self.grammar(valueClose: true)
        #expect(F.walk(Self.frame(note: value), grammar) != nil, "\(value.debugDescription)")
        #expect(try Self.parsed(Self.frame(note: value)).note == .string(value), "\(value.debugDescription)")
        // As the last parameter, before `</function>`.
        let last = Self.call + Self.ticket + "<parameter=note>\n" + value + "\n</parameter>\n" + Self.end
        #expect(F.walk(last, grammar) != nil, "\(value.debugDescription)")
        #expect(try Self.parsed(last).note == .string(value), "\(value.debugDescription)")
    }

    /// The limitation both halves share: a value cannot hold `</parameter>`
    /// before whitespace and `<parameter=` or `</function>`; written, it closes.
    @Test func theTagBeforeAContinuationAlwaysCloses() throws {
        let grammar = try Self.grammar(valueClose: true)
        #expect(F.walk(Self.noteOpen + "a</parameter> <parameter=tag>", grammar)
            == F.walk(Self.noteOpen + "a\n</parameter>\n<parameter=tag>", grammar))
        let content = Self.noteOpen + "a</parameter> <parameter=tag>\nb\n</parameter>\n" + Self.ticket + Self.end
        #expect(try Self.parsed(content).note == .string("a"))
    }

    /// Masks equal the transitions in a text value, also right after its tag,
    /// where `=` (no `>`) can close it and the key after it is held.
    @Test(arguments: [true, false])
    func textValueMasksMatchSimulation(valueClose: Bool) throws {
        let vocabulary = try Self.vocabulary()
        let grammar = try Self.grammar(valueClose: valueClose, vocabulary: vocabulary)
        let all = Self.noteOpen + "hi\n</parameter>\n" + Self.ticket + "<parameter=tag>\nx"
        var prefixes = [Self.noteOpen, Self.noteOpen + "use", Self.noteOpen + "use </par", Self.noteOpen + "use </parameter>",
                        Self.noteOpen + "use </parameter>\n", Self.noteOpen + "use </parameter>\n<",
                        Self.noteOpen + "use </parameter>\n<parameter", all + "</parameter>", all + "</parameter>\n</func"]
        if valueClose {
            // Off, a given parameter's `<parameter` is refused at its `p`; on, at its `=`.
            prefixes += [all + "</parameter>\n<parameter", Self.noteOpen + "use </parameter> to", Self.noteOpen + "use </parameter>\n</p",
                         Self.noteOpen + "use </parameter>\u{0B}", Self.noteOpen + "use </parameter>\n</function"]
        }
        for prefix in prefixes {
            var state = grammar.initialState
            for byte in prefix.utf8 {
                state = try #require(grammar.nextState(state: state, tokenID: Int(byte)), "\(prefix.debugDescription)")
            }
            #expect(QwenStrictToolWholeAnswerTests.maskMatchesSimulation(grammar, vocabulary, state: state),
                    "\(prefix.debugDescription)")
        }
    }

    /// A forced choice holds the same values (`ToolArgumentGrammar`'s forced constraint).
    @Test func aForcedCallHoldsTheSameValue() throws {
        let grammar = try Self.grammar(valueClose: true, choice: #"{"type":"function","function":{"name":"add_note"}}"#,
                                       requiresCall: true)
        #expect(!F.allows("Sure.", grammar, after: ""), "forced: only a call")
        let end = try #require(F.walk(Self.repro, grammar))
        #expect(grammar.nextState(state: end, tokenID: F.imEnd) == -1)
    }

    /// Nemotron 3.5 reads the same values (its parser shares the scanner),
    /// also in a bare `<function=` frame, which `</function>` closes.
    @Test func nemotronFramesHoldTheSameValues() throws {
        let profile = QwenStrictToolGrammar.nemotronProfile
        var pieces = [[UInt8]](repeating: [], count: profile.vocabularySize)
        for byte in 0..<256 { pieces[1000 + byte] = [UInt8(byte)] }
        for token in profile.pieceTokens + profile.answerEOS { pieces[token.id] = Array(token.spelling.utf8) }
        let stops: Set<Int> = Set(profile.answerEOS.map(\.id))
        let vocabulary = try JSONAnswerVocabulary(pieces: pieces, profile: profile, stopTokenIDs: stops)
        let (_, prepared) = try F.prepared(F.body(tools: Self.noteTool))
        let schema = try QwenStrictToolSchema(declared: try #require(prepared.declaredTools),
            rendered: try #require(prepared.tools), forbidding: QwenStrictToolGrammar.nemotronForbiddenMarkers,
            family: profile.family)
        let grammar = try QwenStrictToolConstraint(schema: schema, vocabulary: vocabulary,
            forbidding: QwenStrictToolGrammar.nemotronForbiddenMarkers, startsInReasoning: false,
            bareFunctionCalls: true, closesValuesInContext: true, maxTokens: 4096)
        func walk(_ text: String) -> Int? {
            var state = grammar.initialState
            for byte in text.utf8 {
                guard let next = grammar.nextState(state: state, tokenID: 1000 + Int(byte)) else { return nil }
                state = next
            }
            return state
        }
        let bare = "<function=add_note>\n<parameter=note>\n" + Self.reproNote + "\n</parameter>\n" + Self.ticket
            + "</function>"
        let closed = try #require(walk(bare))
        #expect(grammar.nextState(state: closed, tokenID: 11) == -1, "the bare frame closed")
        #expect(walk(Self.repro) != nil)
        // In a bare frame `</function>` alone still ends the frame for its parser: never value text.
        #expect(walk("<function=add_note>\n<parameter=note>\nx </function>") == nil)
    }

    // MARK: - The call end guard

    static func guardVocabulary() throws -> JSONAnswerVocabulary {
        let profile = QwenStrictToolGrammar.profile
        var pieces = [[UInt8]](repeating: [], count: profile.vocabularySize)
        for byte in 0..<256 { pieces[byte] = [UInt8(byte)] }
        for token in profile.pieceTokens + profile.answerEOS { pieces[token.id] = Array(token.spelling.utf8) }
        return try JSONAnswerVocabulary(pieces: pieces, profile: profile, stopTokenIDs: F.stops)
    }

    /// Whether the turn may end after `text` under the guard (`QwenCallEndGuardTests.endsTurn`).
    static func guardEndsTurn(_ text: String, valueClose: Bool) throws -> Bool {
        let constraint = try QwenCallEndGuardConstraint(vocabulary: guardVocabulary(), mode: .named("add_note"),
            startsInReasoning: false, closesValuesInContext: valueClose, maxTokens: 4096)
        var state = constraint.initialState
        for token in QwenByteTestTokenizer.tokens(text) {
            state = try #require(constraint.nextState(state: state, tokenID: token), "\(text.debugDescription)")
        }
        return constraint.nextState(state: state, tokenID: F.imEnd) == -1
    }

    /// The guard holds the turn through the whole value, to the real close.
    @Test func theCallEndGuardHoldsTheTurnToTheRealClose() throws {
        for text in [Self.noteOpen + "use </parameter> to", Self.noteOpen + "use </parameter>\noops",
                     Self.noteOpen + "x</parameter>\u{0B}<parameter=tag>", Self.noteOpen + "x</parameter>\n</p",
                     Self.noteOpen + "x</parameter> <parameter=tag>\ny", Self.noteOpen + "x</parameter>\n</function>"] {
            #expect(try !Self.guardEndsTurn(text, valueClose: true), "\(text.debugDescription)")
        }
        for content in [Self.repro, Self.frame(note: "line\n</parameter>"), Self.frame(note: "</parameter>")] {
            #expect(try Self.guardEndsTurn(content, valueClose: true), "\(content.debugDescription)")
        }
        // `</parameter>`, whitespace, `</tool_call>`: the SDK's frame scanner ends
        // the value and the frame there (`QwenXMLValueClose.Lookahead(frameEnd:)`),
        // and the guard releases, as at any `</tool_call>` in a value.
        #expect(try Self.guardEndsTurn(Self.noteOpen + "x\n</parameter>\n</tool_call>", valueClose: true))
        #expect(try Self.guardEndsTurn(Self.noteOpen + "x</parameter></tool_call>", valueClose: true))
        // Off, as before: text after a value's `</parameter>` releases the guard.
        #expect(try Self.guardEndsTurn(Self.noteOpen + "use </parameter> to", valueClose: false))
        #expect(try !Self.guardEndsTurn(Self.noteOpen + "use </parameter>\n<", valueClose: false))
    }

    // MARK: - The forced call (HTTP 422 before)

    /// Qwen4's forced framing (`Qwen4NativeToolConstraint`, the grammar off)
    /// closes the frame at its real `</tool_call>`, and the parser now reads
    /// the named call, so validation passes: before, it found no call and the
    /// request failed as `tool_noncompliance` (HTTP 422 "Inference generation failed.").
    @Test func aForcedNamedCallHoldingTheTagIsTheCall() throws {
        let body = String(Self.repro.dropFirst("<tool_call>".count).dropLast("</tool_call>".count))
        let framing = try Qwen4NativeToolConstraint(mode: .named("add_note"), maxTokens: 512,
            vocabulary: Qwen4ToolFramingVocabulary(pieces: ["<eos>", "<tool_call>", body, "</tool_call>"],
                                                   stopTokenIDs: [0]),
            nativePrefix: "<think></think>", allowsParallel: false, allowedToolNames: ["add_note"])
        var state = 0
        for token in [1, 2, 3] {
            #expect(framing.nextState(state: state, tokenID: 0) == nil, "no end before the frame closes")
            state = try #require(framing.nextState(state: state, tokenID: token))
        }
        #expect(framing.nextState(state: state, tokenID: 0) == -1)
        let (request, prepared) = try F.prepared(F.body(
            tools: Self.noteTool, choice: #"{"type":"function","function":{"name":"add_note"}}"#), modelType: "qwen3_5")
        let calls = try F.calls(Self.repro, request, prepared)
        #expect(calls.map { $0.function.arguments["note"] } == [.string(Self.reproNote)])
    }

    @Test func theSwitchIsTheSDKsAndIsForwarded() {
        #expect(QwenXMLValueClose.environmentKey == "DARKBLOOM_QWEN_VALUE_CLOSE")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(QwenXMLValueClose.environmentKey))
    }
}
