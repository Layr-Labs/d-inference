// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// `QwenToolWhitespaceCap`: in a held Qwen call frame, each run of whitespace
/// the call parser skips holds at most 64 bytes. The cap is per run, never per
/// value, and JSON strings and text values are content and never capped.
@Suite("Qwen call frames: skipped whitespace runs are capped")
struct QwenToolWhitespaceCapTests {
    private typealias F = StrictToolFixture
    static let cap = QwenStrictToolBoundary.maximumWhitespaceRun

    /// QUAL's fz20261204-038 tool, as the coordinator sorts it: `order` is a
    /// number whose description primes "Tab\tseparated" values.
    static let fz038 = #"""
    [{"type":"function","function":{"name":"get_item_limit","parameters":{"type":"object","properties":{
      "order":{"type":"number","minimum":17.94,"maximum":203.34,"description":"Line one\nline two. Tab\tseparated."},
      "query":{"type":"array","minItems":1,"items":{"type":"object","additionalProperties":false,
        "properties":{"priority_status":{"type":["string","null"]},"radius":{"type":["number","null"]},
                      "rate_tag":{"type":"integer","enum":[11,39]}},"required":["priority_status"]}}},
      "required":["query"]}}}]
    """#
    static let named = #"{"type":"function","function":{"name":"get_item_limit"}}"#
    static let fz038Prefix = "<tool_call>\n<function=get_item_limit>\n<parameter=query>\n"
        + "[{\"priority_status\": \"high\"}]\n</parameter>\n<parameter=order>\n100.5"
    static let close = "\n</parameter>\n</function>\n</tool_call>"

    static func forced(_ tools: String, choice: String, capped: Bool) throws -> QwenStrictToolConstraint {
        let (request, prepared) = try F.prepared(F.body(tools: tools, choice: choice), modelType: "qwen4_moe")
        let constraint = QwenToolWhitespaceCap.$override.withValue(capped) {
            QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request, tokenizer: F.handle,
                modelType: "qwen4_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
                promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
                argumentGrammar: ToolArgumentGrammarTests.on)
        }
        return try #require(constraint)
    }

    static func auto(capped: Bool) throws -> QwenStrictToolConstraint {
        let body = F.body(tools: ToolArgumentGrammarTests.tools)
        let constraint = try QwenToolWhitespaceCap.$override.withValue(capped) {
            try ToolArgumentGrammarTests.constraint(body)
        }
        return try #require(constraint)
    }

    static func blanks(_ count: Int) -> String {
        String((0 ..< count).map { $0 % 2 == 0 ? Character("\t") : Character(" ") })
    }

    static func token(_ text: String) -> Int { QwenByteTestTokenizer.tokens(text)[0] }

    /// fz-038: "100.5\t200.75" cannot be written for a number, so after the
    /// tab only blanks or the close remain. Capped, the run ends at 64 and
    /// the close is all that is left; the call completes.
    @Test func aRunAfterANumberIsCappedAndTheCallStillCloses() throws {
        let capped = try Self.forced(Self.fz038, choice: Self.named, capped: true)
        let uncapped = try Self.forced(Self.fz038, choice: Self.named, capped: false)
        for constraint in [capped, uncapped] {
            #expect(F.walk(Self.fz038Prefix + "\t2", constraint) == nil, "the second number is refused either way")
            #expect(F.walk(Self.fz038Prefix + Self.close, constraint) != nil)
        }
        let full = try #require(F.walk(Self.fz038Prefix + Self.blanks(Self.cap), capped))
        #expect(F.walk(Self.fz038Prefix + Self.blanks(Self.cap + 1), capped) == nil)
        let allowed = capped.allowedTokenIDs(state: full, remainingTokens: 400)
        #expect(!allowed.maskContains(Self.token("\t")) && !allowed.maskContains(Self.token(" ")))
        #expect(!allowed.maskContains(Self.token("\r")))
        #expect(allowed.maskContains(Self.token("\n")))
        let called = try #require(F.walk(Self.close, capped, from: full))
        #expect(capped.nextState(state: called, tokenID: F.imEnd) == -1)
        // Off: any number, as before.
        #expect(F.walk(Self.fz038Prefix + Self.blanks(300), uncapped) != nil)
    }

    /// The cap is per run, not per value: a tab after every comma, many runs
    /// in one value, is admitted however long the value grows.
    @Test func theCapIsPerRunNotPerValue() throws {
        let constraint = try Self.auto(capped: true)
        let open = "<tool_call>\n<function=place_order>\n<parameter=items>\n"
        let run = Self.blanks(Self.cap)
        let items = "[" + (1 ... 12).map { "{\"sku\":\(run)\"A-\($0)\",\t\"qty\":\t\($0)}" }.joined(separator: ",\t")
            + "\t]"
        #expect(F.walk(open + items + "\n</parameter>\n", constraint) != nil)
        #expect(F.walk(open + "[1,\t2,\t3]", constraint) == nil, "items are objects")
        #expect(F.walk(open + "[{\"sku\":" + Self.blanks(Self.cap + 1), constraint) == nil)
        #expect(F.walk(open + Self.blanks(Self.cap) + "[", constraint) != nil, "before the value too")
        #expect(F.walk(open + Self.blanks(Self.cap + 1), constraint) == nil)
    }

    /// JSON strings and text values are content: their blanks never count.
    @Test func stringsAndTextValuesAreNeverCapped() throws {
        let constraint = try Self.auto(capped: true)
        let blanks = String(repeating: " ", count: 300)
        let call = "<tool_call>\n<function=place_order>\n<parameter=customer>\n{\"name\": \"\(blanks)Ada\", \"zip\": 1}"
            + "\n</parameter>\n<parameter=code>\n\(blanks)x\(blanks)\n</parameter>\n"
        #expect(F.walk(call, constraint) != nil)
    }

    /// A forced answer: blanks before `<tool_call>` and between it and
    /// `<function=` are capped the same way; off, any number.
    @Test func aForcedAnswersFramingRunsAreCapped() throws {
        let capped = try Self.forced(Self.fz038, choice: Self.named, capped: true)
        let uncapped = try Self.forced(Self.fz038, choice: Self.named, capped: false)
        let lines = String(repeating: "\n", count: Self.cap)
        #expect(F.walk(lines + Self.fz038Prefix, capped) != nil)
        #expect(F.walk(lines + "\n", capped) == nil)
        #expect(F.walk("<tool_call>" + Self.blanks(Self.cap) + "<function=get_item_limit>", capped) != nil)
        #expect(F.walk("<tool_call>" + Self.blanks(Self.cap + 1), capped) == nil)
        #expect(F.walk(lines + lines + "<tool_call>" + Self.blanks(200) + "<function=get_item_limit>", uncapped) != nil)
    }

    // MARK: - Multi-byte pieces at the cap (TESTAUDIT)

    /// Whitespace pieces as a real Qwen vocabulary has them: runs of spaces
    /// and tabs, and blanks ending in a line break.
    static let whitespacePieces = ["  ", "    ", "        ", "\t\t", "\t\t\t\t", " \t",
                                   " \n", "\t\n", "  \n", "\r\n", "\n\n"]
    static let firstWhitespacePiece = 400

    static func whitespaceVocabulary() throws -> JSONAnswerVocabulary {
        let profile = QwenStrictToolGrammar.profile
        var pieces = [[UInt8]](repeating: [], count: profile.vocabularySize)
        for byte in 0 ..< 256 { pieces[byte] = [UInt8(byte)] }
        for (offset, text) in whitespacePieces.enumerated() { pieces[firstWhitespacePiece + offset] = Array(text.utf8) }
        for token in profile.pieceTokens + profile.answerEOS { pieces[token.id] = Array(token.spelling.utf8) }
        return try JSONAnswerVocabulary(pieces: pieces, profile: profile, stopTokenIDs: F.stops)
    }

    static func piece(_ text: String) -> Int { firstWhitespacePiece + whitespacePieces.firstIndex(of: text)! }

    static func held(_ vocabulary: JSONAnswerVocabulary, requiresCall: Bool) throws -> QwenStrictToolConstraint {
        let (_, prepared) = try F.prepared(F.body(tools: F.order))
        let schema = try QwenStrictToolSchema(declared: try #require(prepared.declaredTools),
            rendered: try #require(prepared.tools), forbidding: QwenStrictToolGrammar.forbiddenMarkers,
            family: QwenStrictToolGrammar.profile.family)
        return try QwenStrictToolConstraint(schema: schema, vocabulary: vocabulary,
            forbidding: QwenStrictToolGrammar.forbiddenMarkers, startsInReasoning: false,
            requiresCall: requiresCall, capsWhitespace: true, maxTokens: 4096)
    }

    static func state(_ constraint: QwenStrictToolConstraint, _ text: String) throws -> Int {
        var state = constraint.initialState
        for byte in text.utf8 {
            state = try #require(constraint.nextState(state: state, tokenID: Int(byte)), "\(text.debugDescription)")
        }
        return state
    }

    /// At runs of 60-64, over the real mask path with multi-byte whitespace
    /// pieces: every mask is exactly what `nextState` accepts; a piece whose
    /// blanks would cross 64 is absent, and one that only finishes the run,
    /// or ends in the line break that closes a complete value, is present.
    @Test(arguments: 60 ... 64)
    func multiBytePiecesMatchTheRunAtTheCap(_ run: Int) throws {
        let vocabulary = try Self.whitespaceVocabulary()
        let auto = try Self.held(vocabulary, requiresCall: false)
        let forced = try Self.held(vocabulary, requiresCall: true)
        let blanks = String(repeating: " ", count: run)
        let number = try Self.state(auto, "<tool_call>\n<function=place_order>\n<parameter=weight>\n100.5" + blanks)
        let nested = try Self.state(auto,
            "<tool_call>\n<function=place_order>\n<parameter=customer>\n{\"name\": \"Ada\"," + blanks)
        let beforeCall = try Self.state(forced, String(repeating: "\n", count: run))
        let afterOpen = try Self.state(forced, "<tool_call>" + blanks)
        let positions = [("number", auto, number), ("nested", auto, nested),
                         ("before <tool_call>", forced, beforeCall), ("after <tool_call>", forced, afterOpen)]
        let room = Self.cap - run
        for (name, constraint, at) in positions {
            #expect(QwenStrictToolWholeAnswerTests.maskMatchesSimulation(constraint, vocabulary, state: at),
                    "\(name) at \(run)")
            let mask = constraint.allowedTokenIDs(state: at, remainingTokens: 100)
            // Blanks only (each a skipped byte everywhere here but after the
            // number, where a line break closes the value instead).
            for text in ["  ", "    ", "        ", "\t\t", "\t\t\t\t", " \t"] {
                #expect(mask.maskContains(Self.piece(text)) == (text.utf8.count <= room),
                        "\(name): \(text.debugDescription) at \(run)")
            }
            for text in [" \n", "\t\n", "  \n", "\r\n"] {
                // After the complete number the line break closes the value; elsewhere it is one more blank.
                let blanksIn = name == "number" ? text.utf8.count - 1 : text.utf8.count
                #expect(mask.maskContains(Self.piece(text)) == (blanksIn <= room),
                        "\(name): \(text.debugDescription) at \(run)")
            }
        }
        let afterNumber = auto.allowedTokenIDs(state: number, remainingTokens: 100)
        #expect(afterNumber.maskContains(10), "the closing line break at \(run)")
        #expect(!afterNumber.maskContains(Self.piece("\n\n")), "the close is \\n</parameter>")
        #expect(forced.allowedTokenIDs(state: beforeCall, remainingTokens: 100).maskContains(Self.piece("\n\n"))
                == (2 <= room))
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = QwenToolWhitespaceCap.environmentKey
        #expect(key == "DARKBLOOM_QWEN_TOOL_WHITESPACE_CAP")
        #expect(QwenToolWhitespaceCap.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!QwenToolWhitespaceCap.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}
