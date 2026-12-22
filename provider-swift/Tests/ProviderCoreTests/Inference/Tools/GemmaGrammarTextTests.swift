// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A byte-level tokenizer for grammar walks: one token per byte (printable
/// ASCII and controls as themselves, other bytes as `<0xNN>` pieces), the
/// three Gemma tool special tokens, and an end token.
struct GemmaByteTokenizer: MLXLMCommon.Tokenizer {
    static let quote = 256, callOpen = 257, callClose = 258, eos = 259
    /// Every other Gemma 4 added token (`GemmaAnswerPieces.controlSpellings`,
    /// not a hand list) and the older escape, function-call and turn tags, as
    /// single tokens from id 260.
    static let otherSpecials: [String] = GemmaAnswerPieces.controlSpellings.filter {
        !["<|\"|>", "<|tool_call>", "<tool_call|>", "<eos>"].contains($0)
    } + ["<escape>", "<start_function_call>", "<end_function_call>", "<start_of_turn>", "<end_of_turn>"]

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { text.utf8.map(Int.init) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        String(decoding: tokenIds.compactMap { $0 >= 0 && $0 < 256 ? UInt8($0) : nil }, as: UTF8.self)
    }
    func convertTokenToId(_ token: String) -> Int? {
        switch token {
        case "<eos>": return Self.eos
        case "<|\"|>": return Self.quote
        case "<|tool_call>": return Self.callOpen
        case "<tool_call|>": return Self.callClose
        default:
            if let index = Self.otherSpecials.firstIndex(of: token) { return 260 + index }
            let bytes = Array(token.utf8)
            return bytes.count == 1 ? Int(bytes[0]) : nil
        }
    }
    func convertIdToToken(_ id: Int) -> String? {
        switch id {
        case 0 ..< 128: return UnicodeScalar(id).map { String(Character($0)) }
        case 128 ..< 256: return String(format: "<0x%02X>", id)
        case Self.quote: return "<|\"|>"
        case Self.callOpen: return "<|tool_call>"
        case Self.callClose: return "<tool_call|>"
        case Self.eos: return "<eos>"
        case 260 ..< 260 + Self.otherSpecials.count: return Self.otherSpecials[id - 260]
        default: return nil
        }
    }
    let bosToken: String? = nil
    let eosToken: String? = "<eos>"
    let unknownToken: String? = nil
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }

    /// A rendered call as tokens: the structure markers as their special
    /// tokens, every other byte as itself.
    static func tokens(_ rendered: String) -> [Int] {
        var out: [Int] = []
        var rest = Substring(rendered)
        let specials: [(String, Int)] = [("<|\"|>", quote), ("<|tool_call>", callOpen), ("<tool_call|>", callClose)]
        while !rest.isEmpty {
            if let (marker, id) = specials.first(where: { rest.hasPrefix($0.0) }) {
                out.append(id)
                rest = rest.dropFirst(marker.count)
            } else {
                let scalar = rest.unicodeScalars.first!
                out += String(scalar).utf8.map(Int.init)
                rest = Substring(rest.unicodeScalars.dropFirst())
            }
        }
        return out
    }
}

/// `GemmaGrammarText`: free strings in a Gemma 4 call grammar may hold tab,
/// line feed, carriage return and `<`, never a structural marker.
@Suite("Gemma call grammar: free text with line breaks, tabs and '<'", .serialized)
struct GemmaGrammarTextTests {
    static let tokenizer = TokenizerHandle(GemmaByteTokenizer(), toolConstraintContractVerified: true)
    static let budget = 4_096

    static func tool(_ properties: [String: MLXLMCommon.JSONValue], required: [String]) -> OpenAITool {
        OpenAITool(function: .init(name: "note", description: "Save a note", parameters: .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
            "additionalProperties": .bool(false),
        ])))
    }

    static let textTool = tool(["text": .object(["type": .string("string")])], required: ["text"])

    static func constraint(_ tool: OpenAITool = textTool, on: Bool) throws -> any CBv2TokenConstraint {
        try GemmaGrammarText.$override.withValue(on) {
            let request = OpenAIChatCompletionRequest(
                model: "gemma-4-test", messages: [.init(role: .user, content: .text("note"))],
                tools: [tool], toolChoice: .mode(.required), parallelToolCalls: false, maxTokens: budget)
            let prepared = try ToolChoicePromptPolicy.prepare(request)
            return try #require(try ToolConstraintFactory.make(
                prepared: prepared, request: request, tokenizer: tokenizer,
                modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
                defaultMaxTokens: budget, stopTokenIDs: [GemmaByteTokenizer.eos]))
        }
    }

    /// Whether the grammar admits `tokens` in full and then the end token.
    static func accepts(_ constraint: any CBv2TokenConstraint, _ tokens: [Int]) -> Bool {
        var state = constraint.initialState
        for (offset, token) in tokens.enumerated() {
            guard constraint.allowedTokenIDs(state: state, remainingTokens: budget - offset).contains(token),
                  let next = constraint.nextState(state: state, tokenID: token) else { return false }
            state = next
        }
        return constraint.allowedTokenIDs(state: state, remainingTokens: budget - tokens.count)
            .contains(GemmaByteTokenizer.eos)
    }

    /// `output` through the release stream's order: the provider's router
    /// with the tool handler (`ToolStreamPreparation.makeHandler`) parses its
    /// call frames into calls; only content events would go on to the
    /// reasoning parser. The calls, the content text, and the error that
    /// ended the stream.
    static func throughRouter(
        _ output: String, request: OpenAIChatCompletionRequest, prepared: ToolChoicePromptPolicy.Prepared
    ) async throws -> (calls: [ToolCall], content: String, error: (any Error)?) {
        var request = request
        request.streamToolCallDeltas = true
        var prepared = prepared
        prepared.clientStreams = true
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "gemma4", streamToolCalls: true)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        upstream.continuation.yield(.chunk(output))
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 30, tokensPerSecond: 0, finishReason: nil))
        upstream.continuation.finish()
        let stream = try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model), toolHandler: handler)
        var calls: [ToolCall] = []
        var content = ""
        do {
            for try await event in stream {
                switch event {
                case .content(let text): content += text
                case .toolCall(let call): calls.append(call)
                case .toolCallDelta(let delta): if let call = delta.completed { calls.append(call) }
                default: break
                }
            }
        } catch {
            return (calls, content, error)
        }
        return (calls, content, nil)
    }

    static func call(_ text: String) -> String {
        "<|tool_call>call:note{text:<|\"|>" + text + "<|\"|>}<tool_call|>"
    }

    static let texts = [
        "line one\nline two", "a\tb\tc", "windows\r\nline", "<b>bold</b> & <i>it</i>",
        "if (a < b) { return a; }", "ends with <", "<|", "<|\"|", "<escape", "<tool_call", "<|tool_call",
        "café 😀 ü", #"back\slash "quoted""#, "", "plain",
    ]

    /// On by default since 0.11.0 (TC): the default-on `auto` call grammar
    /// would otherwise hold every string to one line.
    @Test func theSwitchIsOnUnlessSetOff() {
        if ProcessInfo.processInfo.environment[GemmaGrammarText.environmentKey] == nil {
            #expect(GemmaGrammarText.enabled)
        }
        #expect(GemmaGrammarText.environmentKey == "DARKBLOOM_GEMMA_GRAMMAR_TEXT")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(GemmaGrammarText.environmentKey))
    }

    /// On: multi-line text, tabs, CR, HTML, a '<' comparison, a lone '<' at
    /// the end, prefixes of every marker, non-ASCII, backslashes and quotes
    /// are all written.
    @Test func onTheGrammarWritesLineBreaksTabsAndLessThan() throws {
        let constraint = try Self.constraint(on: true)
        for text in Self.texts {
            #expect(Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call(text))), "\(text.debugDescription)")
        }
    }

    /// Off: today's grammar, byte for byte: no tab, line break or '<'.
    @Test func offTheGrammarIsTodays() throws {
        let constraint = try Self.constraint(on: false)
        #expect(Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call("plain café 😀"))))
        for text in ["line one\nline two", "a\tb", "x\ry", "a < b"] {
            #expect(!Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call(text))), "\(text.debugDescription)")
        }
        let compiled = try ToolConstraintSchemaCompiler.compile(tools: [Self.textTool], mode: .required)
        let offNodes = try GemmaGrammarText.$override.withValue(false) {
            var builder = GemmaByteNFABuilder()
            return try builder.build(tools: compiled, allowsParallel: false).nodes.count
        }
        let defaultNodes = try {
            var builder = GemmaByteNFABuilder()
            return try builder.build(tools: compiled, allowsParallel: false).nodes.count
        }()
        // Unset is on since 0.11.0 (TC): the wide alphabet builds more states.
        if ProcessInfo.processInfo.environment[GemmaGrammarText.environmentKey] == nil {
            #expect(offNodes < defaultNodes, "unset is on")
        }
    }

    /// The boundary stays shut: none of the six structural markers can be
    /// spelled inside a string, as bytes or as a special token; '<' followed
    /// by anything else is text.
    @Test func noStructuralMarkerCanBeWrittenInsideAString() throws {
        let constraint = try Self.constraint(on: true)
        for marker in GemmaGrammarText.structuralMarkers {
            let asBytes = GemmaByteTokenizer.tokens("<|tool_call>call:note{text:<|\"|>")
                + Array(("a" + marker + "b").utf8).map(Int.init)
                + GemmaByteTokenizer.tokens("<|\"|>}<tool_call|>")
            #expect(!Self.accepts(constraint, asBytes), "\(marker) spelled in bytes")
            #expect(!Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call("a" + marker + "b"))),
                    "\(marker) as a token")
        }
        // The quote marker closes the string only where the string ends.
        #expect(Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call("a<|\"b"))))
        #expect(Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call("a<|tool"))))
    }

    /// The refused spellings: every structural marker, every Gemma 4 added
    /// token and the older end-of-turn tag; each starts with '<', holds no
    /// other '<', and is no prefix of another (the trie relies on both). Each,
    /// spelled in bytes inside a string, is rejected; '<' text is not.
    @Test func noRefusedSpellingCanBeWrittenInsideAString() throws {
        let spellings = GemmaGrammarText.refusedSpellings
        #expect(Set(GemmaGrammarText.structuralMarkers).isSubset(of: spellings))
        #expect(Set(GemmaAnswerPieces.controlSpellings).isSubset(of: spellings))
        #expect(spellings.contains("<end_of_turn>"))
        for spelling in spellings {
            #expect(spelling.hasPrefix("<") && !spelling.dropFirst().contains("<"), "\(spelling)")
            #expect(!spellings.contains { $0 != spelling && $0.hasPrefix(spelling) }, "\(spelling) prefixes another")
        }
        let constraint = try Self.constraint(on: true)
        let open = GemmaByteTokenizer.tokens("<|tool_call>call:note{text:<|\"|>")
        let close = GemmaByteTokenizer.tokens("<|\"|>}<tool_call|>")
        for spelling in spellings {
            let tokens = open + Array(("x" + spelling + "y").utf8).map(Int.init) + close
            #expect(!Self.accepts(constraint, tokens), "\(spelling) spelled in bytes")
            let cut = String(spelling.dropLast())
            #expect(Self.accepts(constraint, open + Array(("x" + cut + "y").utf8).map(Int.init) + close),
                    "\(cut) (one byte short) is text")
        }
    }

    /// No other special token can be written inside a string, on or off: a
    /// token spelled `<…>` has no byte piece in the grammar's vocabulary
    /// unless it is one of the three tool specials (`GemmaTokenVocabulary`),
    /// and of those the two call tags are refused inside a string and the
    /// quote only closes it. A byte-level '<' is still text.
    @Test func noOtherSpecialTokenCanBeWrittenInsideAString() throws {
        for on in [true, false] {
            let constraint = try Self.constraint(on: on)
            var state = constraint.initialState
            let prefix = GemmaByteTokenizer.tokens("<|tool_call>call:note{text:<|\"|>a")
            for (offset, token) in prefix.enumerated() {
                state = try #require(constraint.nextState(state: state, tokenID: token), "offset \(offset)")
            }
            let allowed = Set(constraint.allowedTokenIDs(state: state, remainingTokens: Self.budget - prefix.count))
            for (index, special) in GemmaByteTokenizer.otherSpecials.enumerated() {
                let id = 260 + index
                #expect(!allowed.contains(id), "\(special) allowed inside a string, on \(on)")
                #expect(constraint.nextState(state: state, tokenID: id) == nil, "\(special), on \(on)")
            }
            #expect(!allowed.contains(GemmaByteTokenizer.callOpen) && !allowed.contains(GemmaByteTokenizer.callClose))
            #expect(allowed.contains(GemmaByteTokenizer.quote), "the quote closes the string")
            // A byte-level '<' may always start the closing quote spelled in
            // bytes; as text ('<' then 'b') only with the switch on.
            #expect(Self.accepts(constraint, GemmaByteTokenizer.tokens(Self.call("a<b"))) == on)
            for special in GemmaByteTokenizer.otherSpecials {
                let tokens = prefix + [260 + GemmaByteTokenizer.otherSpecials.firstIndex(of: special)!]
                    + GemmaByteTokenizer.tokens("b<|\"|>}<tool_call|>")
                #expect(!Self.accepts(constraint, tokens), "\(special) inside a string, on \(on)")
            }
        }
    }

    /// The mask's cost on the production Gemma vocabulary, off vs on: how
    /// many tokens leave the string fast path (they hold a control byte or
    /// '<'), and the first mask of a free-string state. Printed for the
    /// record; it asserts only that both masks admit the closing quote.
    @Test(.enabled(if: ModelScanner.resolveLocalPath(modelID: "mlx-community/gemma-4-26B-A4B-it-qat-4bit") != nil))
    func theMaskCostOnTheProductionVocabulary() async throws {
        let directory = try #require(ModelScanner.resolveLocalPath(modelID: "mlx-community/gemma-4-26B-A4B-it-qat-4bit"))
        let loaded = try await LocalTokenizerLoader().load(from: directory)
        let handle = TokenizerHandle(loaded, toolConstraintContractVerified:
            Gemma4ToolConstraintContract.isVerified(modelType: "gemma4_text", modelDirectory: directory))
        let eos = try #require(loaded.convertTokenToId("<eos>") ?? loaded.convertTokenToId("<end_of_turn>"))
        let quote = try #require(loaded.convertTokenToId("<|\"|>"))
        let vocabulary = try GemmaTokenVocabulary(tokenizer: loaded, stopTokenIDs: [eos])
        let breaking = vocabulary.pieces.filter { $0?.contains(where: { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) == true }
        var report = ["string-safe \(vocabulary.stringSafeTokenIDs.count), not \(vocabulary.nonStringSafeTokenIDs.count), "
            + "holding a tab / LF / CR \(breaking.count), holding '<' \(vocabulary.tokensWithLessThan.count)"]
        for on in [false, true] {
            let request = OpenAIChatCompletionRequest(
                model: "gemma-4-26b-qat-4bit", messages: [.init(role: .user, content: .text("note"))],
                tools: [Self.textTool], toolChoice: .mode(.required), parallelToolCalls: false, maxTokens: 512)
            let constraint = try GemmaGrammarText.$override.withValue(on) {
                try #require(try ToolConstraintFactory.make(
                    prepared: try ToolChoicePromptPolicy.prepare(request), request: request, tokenizer: handle,
                    modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
                    defaultMaxTokens: 512, stopTokenIDs: [eos]))
            }
            var state = constraint.initialState
            for token in loaded.encode(text: "<|tool_call>call:note{text:<|\"|>", addSpecialTokens: false) {
                guard let next = constraint.nextState(state: state, tokenID: token) else {
                    Issue.record("the production tokenizer's envelope did not walk")
                    return
                }
                state = next
            }
            let clock = ContinuousClock()
            var allowed: [Int] = []
            let elapsed = clock.measure { allowed = constraint.allowedTokenIDs(state: state, remainingTokens: 400) }
            #expect(allowed.contains(quote))
            // The tokenizer's own special tokens (every entry spelled `<…>`),
            // enumerated rather than listed: none but the quote is allowed.
            let allowedSet = Set(allowed)
            let toolSpecials: Set<String> = ["<|\"|>", "<|tool_call>", "<tool_call|>"]
            var specials = 0
            for id in 0 ..< vocabulary.pieces.count {
                guard let spelling = loaded.convertIdToToken(id), spelling.hasPrefix("<"), spelling.hasSuffix(">"),
                      spelling.count > 2, !spelling.hasPrefix("<0x") else { continue }
                specials += 1
                // By construction: no byte piece for any '<…>' entry but the three tool specials.
                #expect((vocabulary.pieces[id] == nil) != toolSpecials.contains(spelling), "\(spelling)")
                if id != quote { #expect(!allowedSet.contains(id), "\(spelling) allowed in a string, on \(on)") }
            }
            report.append("on \(on): first free-string mask \(elapsed), \(allowed.count) tokens allowed; "
                + "\(specials) '<…>' entries checked")
        }
        print(report.joined(separator: "\n"))
    }

    /// Only tab, line feed and carriage return join the alphabet; every other
    /// control byte and DEL stay refused.
    @Test func otherControlBytesStayRefused() throws {
        let constraint = try Self.constraint(on: true)
        for byte: UInt8 in [0x00, 0x01, 0x08, 0x0B, 0x0C, 0x0E, 0x1B, 0x1F, 0x7F] {
            let tokens = GemmaByteTokenizer.tokens("<|tool_call>call:note{text:<|\"|>") + [Int(byte)]
                + GemmaByteTokenizer.tokens("<|\"|>}<tool_call|>")
            #expect(!Self.accepts(constraint, tokens), "byte \(byte)")
        }
    }

    /// The parser reads what the grammar wrote: a raw line break, tab, CR or
    /// '<' comes back as the same characters in valid JSON and passes the
    /// argument check.
    @Test func whatTheGrammarWritesTheParserReadsBack() async throws {
        let constraint = try Self.constraint(on: true)
        var request = OpenAIChatCompletionRequest(
            model: "gemma-4-test", messages: [.init(role: .user, content: .text("note"))],
            tools: [Self.textTool], toolChoice: .mode(.auto), parallelToolCalls: false, maxTokens: Self.budget)
        request.stream = true
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        prepared.validatesAutoCallsBeforeStart = true
        for text in Self.texts {
            let rendered = Self.call(text)
            #expect(Self.accepts(constraint, GemmaByteTokenizer.tokens(rendered)))
            // As the release stream reads it: the provider's router and the
            // tool handler parse the frame into a call; the reasoning parser
            // sees content events only.
            let routed = try await Self.throughRouter(rendered, request: request, prepared: prepared)
            #expect(routed.error == nil, "\(text.debugDescription): \(String(describing: routed.error))")
            #expect(routed.content.isEmpty, "a call, not text")
            let parsed = try #require(routed.calls.first, "\(text.debugDescription)")
            #expect(routed.calls.count == 1)
            #expect(parsed.function.arguments == ["text": .string(text)], "\(text.debugDescription)")
            let json = try parsed.function.encodedArguments()
            let decoded = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(decoded["text"] as? String == text, "valid JSON with the same characters")
            try ToolConstraintValidation.validate([parsed], prepared: prepared, responseStarted: false)
        }
    }

    /// The wider alphabet stays within the grammar's state cap on the three
    /// synthetic tool sets (each tool as written, else widened).
    @Test func theStateCountStaysUnderTheCap() throws {
        var report: [String] = []
        for set in GemmaToolSetFixtures.sets {
            let tools = try JSONDecoder().decode([OpenAITool].self, from: Data(set.json.utf8))
            let compiled = tools.compactMap { tool in
                (try? ToolConstraintSchemaCompiler.compile(tools: [tool], mode: .required))?.first
                    ?? ForcedToolWiden.widenedTools([tool], mode: .required)?.first
            }
            func count(_ on: Bool) throws -> Int {
                try GemmaGrammarText.$override.withValue(on) {
                    var builder = GemmaByteNFABuilder()
                    return try builder.build(tools: compiled, allowsParallel: true).nodes.count
                }
            }
            let off = try count(false), on = try count(true)
            #expect(on <= GemmaByteNFABuilder.maxStates, "\(set.name): \(on) states")
            report.append("\(set.name): \(compiled.count) of \(tools.count) tools; states off \(off), on \(on)")
        }
        print(report.joined(separator: "\n"))
    }

    /// The mask stays a pure function of the state: the same walk twice
    /// gives the same answers.
    @Test func theMaskIsAPureFunctionOfTheState() throws {
        let constraint = try Self.constraint(on: true)
        let tokens = GemmaByteTokenizer.tokens(Self.call("a\nb<c"))
        var first: [[Int]] = [], second: [[Int]] = []
        for pass in 0 ..< 2 {
            var state = constraint.initialState
            for (offset, token) in tokens.enumerated() {
                let allowed = constraint.allowedTokenIDs(state: state, remainingTokens: Self.budget - offset).sorted()
                if pass == 0 { first.append(allowed) } else { second.append(allowed) }
                state = try #require(constraint.nextState(state: state, tokenID: token))
            }
        }
        #expect(first == second)
    }
}
