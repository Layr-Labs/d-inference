// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// F32: while `DARKBLOOM_QWEN_VALUE_CLOSE` decides whether a text value's
/// `</parameter>` closed it, the held frame simulates only the pieces that
/// can be refused there (`QwenValueCloseFastMask`). The mask must be the
/// full simulation's, as a set, in every such state.
@Suite("Qwen value close: the pending mask simulates only what it can refuse")
struct QwenValueCloseFastMaskTests {
    private typealias F = StrictToolFixture
    private typealias V = QwenValueCloseTests

    /// The note's close pending with the ticket (required) still to come; with
    /// it given and the tag open; with every parameter given. `open` starts the
    /// frame and its note: `V.noteOpen`, or a bare `<function=` frame's.
    static func pendingPrefixes(open: String = QwenValueCloseTests.noteOpen) -> [String] {
        let noteOnly = open + "use </parameter>"
        let ticketGiven = open + "a\n</parameter>\n<parameter=ticket_id>\nT-7\n</parameter>"
        let allGiven = ticketGiven + "\n<parameter=tag>\nx\n</parameter>"
        let suffixes = ["", "\n", " \t\r\n", "\n\n\n", "\n<", "\n</", "\n</f", "\n</function", "\n<p", "\n<parameter",
                        "\n</p", "\n</param", "\n</parameter", " </parameter>", "\n</parameter>\n", "<", "</"]
        return [noteOnly, ticketGiven, allGiven].flatMap { base in suffixes.map { base + $0 } }
    }

    static func grammar(fast: Bool, vocabulary: JSONAnswerVocabulary, forced: Bool = false) throws
        -> QwenStrictToolConstraint {
        try QwenValueCloseFastMask.$override.withValue(fast ? .everyFamily : .off) {
            try V.grammar(valueClose: true,
                          choice: forced ? #"{"type":"function","function":{"name":"add_note"}}"# : nil,
                          requiresCall: forced, vocabulary: vocabulary)
        }
    }

    /// One call frame family on a CPU-only vocabulary: Qwen's (`<tool_call>`
    /// frames) or Nemotron's, whose parser also reads a bare `<function=…>`
    /// frame and where `</function>` is a watched marker in values
    /// (`bareText`). Byte pieces, the multi-byte pieces and the pinned markers.
    struct Frame {
        let grammar: QwenStrictToolConstraint
        let vocabulary: JSONAnswerVocabulary
        let stops: Set<Int>
        let open: String
        let end: String
        let tokens: (String) -> [Int]

        init(bare: Bool, fast: Bool) throws {
            guard bare else {
                let vocabulary = try V.vocabulary()
                self.vocabulary = vocabulary
                grammar = try QwenValueCloseFastMaskTests.grammar(fast: fast, vocabulary: vocabulary)
                stops = F.stops
                open = V.noteOpen
                end = V.end
                tokens = { QwenByteTestTokenizer.tokens($0) }
                return
            }
            let profile = QwenStrictToolGrammar.nemotronProfile
            var pieces = [[UInt8]](repeating: [], count: profile.vocabularySize)
            for byte in 0..<256 { pieces[1000 + byte] = [UInt8(byte)] }
            let pinned = Set((profile.pieceTokens + profile.answerEOS).map(\.id))
            var id = 2000
            for text in V.multiBytePieces {
                while pinned.contains(id) { id += 1 }
                pieces[id] = Array(text.utf8)
                id += 1
            }
            for token in profile.pieceTokens + profile.answerEOS { pieces[token.id] = Array(token.spelling.utf8) }
            let stops = Set(profile.answerEOS.map(\.id))
            let vocabulary = try JSONAnswerVocabulary(pieces: pieces, profile: profile, stopTokenIDs: stops)
            let (_, prepared) = try F.prepared(F.body(tools: V.noteTool))
            guard let declared = prepared.declaredTools, let rendered = prepared.tools else {
                throw ToolConstraintSchemaError.invalid("the note tool did not prepare")
            }
            let schema = try QwenStrictToolSchema(declared: declared, rendered: rendered,
                forbidding: QwenStrictToolGrammar.nemotronForbiddenMarkers, family: profile.family)
            grammar = try QwenStrictToolConstraint(schema: schema, vocabulary: vocabulary,
                forbidding: QwenStrictToolGrammar.nemotronForbiddenMarkers, startsInReasoning: false,
                bareFunctionCalls: true, closesValuesInContext: true, fastValueCloseMask: fast, maxTokens: 4096)
            self.vocabulary = vocabulary
            self.stops = stops
            open = "<function=add_note>\n<parameter=note>\n"
            end = "</function>"
            tokens = { $0.utf8.map { 1000 + Int($0) } }
        }

        func walk(_ text: String) -> Int? {
            var state = grammar.initialState
            for token in tokens(text) {
                guard grammar.allowedTokenIDs(state: state, remainingTokens: 1_000).maskContains(token),
                      let next = grammar.nextState(state: state, tokenID: token) else { return nil }
                state = next
            }
            return state
        }

        /// The mask equals every piece and stop the grammar steps on, simulated one by one.
        func maskMatchesSimulation(state: Int) -> Bool {
            let mask = grammar.allowedTokenIDs(state: state, remainingTokens: 100)
            let expected = (vocabulary.pieceTokenIDs + stops).sorted()
                .filter { grammar.nextState(state: state, tokenID: $0) != nil }
            return mask == expected
        }
    }

    @Test(arguments: [(true, false), (false, false), (true, true), (false, true)])
    func pendingMasksMatchTheSimulation(fast: Bool, bare: Bool) throws {
        let frame = try Frame(bare: bare, fast: fast)
        #expect(frame.grammar.fastValueCloseMask == fast)
        var pending = 0
        for prefix in Self.pendingPrefixes(open: frame.open) {
            // A prefix the grammar refuses (a key no longer open) reaches no state.
            guard let state = frame.walk(prefix) else { continue }
            if frame.grammar.isPendingValueClose(state: state) { pending += 1 }
            #expect(frame.maskMatchesSimulation(state: state), "\(prefix.debugDescription)")
        }
        #expect(pending >= 30, "pending states reached: \(pending)")
        if bare {
            // `</function>` in a bare frame's value ends the frame for its parser: refused unless it closes the call.
            #expect(frame.walk(frame.open + "x </function>") == nil)
        }
    }

    /// SplitMix64: a seeded generator, so a failing value replays from its seed.
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Random values built from the fragments the watch reacts to: the fast and
    /// full grammars agree on every mask and every transition, step by step, in
    /// `<tool_call>` frames and bare ones. Seeded: the seed is in every failure
    /// (replay with `DARKBLOOM_TEST_VALUE_CLOSE_SEED`).
    @Test(arguments: [false, true])
    func randomValuesKeepEveryMaskAndTransition(bare: Bool) throws {
        let seed = ProcessInfo.processInfo.environment["DARKBLOOM_TEST_VALUE_CLOSE_SEED"].flatMap { UInt64($0) }
            ?? UInt64.random(in: 1...UInt64.max)
        print("QwenValueCloseFastMask random values (bare: \(bare)) seed \(seed)")
        let fast = try Frame(bare: bare, fast: true)
        let full = try Frame(bare: bare, fast: false)
        let fragments = ["</parameter>", "<parameter=", "</function>", "<parameter=ticket_id>", "<parameter=tag>",
                         "\n", " ", "\t", "\r", "<", "</", "=", ">", "a", "x", "</p", "aram", "eter>", "\u{0B}",
                         "</tool_call>", "<pizza>", "é"]
        var generator = SeededGenerator(state: seed)
        var pending = 0, steps = 0
        for _ in 0..<100 {
            let value = (0..<Int.random(in: 1...12, using: &generator))
                .map { _ in fragments.randomElement(using: &generator)! }.joined()
            let text = fast.open + value + "\n</parameter>\n" + V.ticket + fast.end
            let context = "seed \(seed) bare \(bare) value \(value.debugDescription)"
            var fastState = fast.grammar.initialState, fullState = full.grammar.initialState
            for token in fast.tokens(text) {
                let fastMask = fast.grammar.allowedTokenIDs(state: fastState, remainingTokens: 1_000)
                let fullMask = full.grammar.allowedTokenIDs(state: fullState, remainingTokens: 1_000)
                #expect(fastMask == fullMask, "\(context)")
                if fast.grammar.isPendingValueClose(state: fastState) { pending += 1 }
                steps += 1
                let fastNext = fast.grammar.nextState(state: fastState, tokenID: token)
                let fullNext = full.grammar.nextState(state: fullState, tokenID: token)
                #expect((fastNext == nil) == (fullNext == nil), "\(context)")
                guard let fastNext, let fullNext else { break }
                fastState = fastNext
                fullState = fullNext
            }
        }
        #expect(pending > 100, "seed \(seed): pending states \(pending) of \(steps) steps")
    }

    /// The finals: `=` and `>` of the continuations and each watched marker's
    /// last byte; a bare frame's `</function>` adds nothing new.
    @Test func theFinalsAreTheContinuationsAndTheMarkers() throws {
        let grammar = try Self.grammar(fast: true, vocabulary: try V.vocabulary())
        #expect(grammar.valueCloseFinals == [UInt8(ascii: "="), UInt8(ascii: ">")])
    }

    static let key = QwenValueCloseFastMask.environmentKey
    static let qwen4 = ["qwen4_moe", "qwen4_moe_text", " QWEN4_MOE "]
    /// Qwen 3.5/3.6/3.8, Flash-Next, Nemotron 3.5: the full simulation unless opted in.
    static let others = ["qwen3_5", "qwen3_5_moe", "qwen4_exp", "qwen4_exp_text", "nemotron_h"]

    /// Unset: Qwen4-35B-A3B's types only; every other family keeps the full simulation.
    @Test func unsetCoversQwen4Only() {
        for raw in [nil, "", " ", "qwen3_5_moe"] {
            let setting = QwenValueCloseFastMask.setting(environment: raw.map { [Self.key: $0] } ?? [:])
            #expect(setting == .defaultTypes, "\(String(describing: raw))")
            for type in Self.qwen4 {
                #expect(QwenValueCloseFastMask.covers(modelType: type, setting: setting), "\(type)")
            }
            for type in Self.others {
                #expect(!QwenValueCloseFastMask.covers(modelType: type, setting: setting), "\(type)")
            }
            #expect(!QwenValueCloseFastMask.covers(modelType: nil, setting: setting))
        }
    }

    /// `0` restores the full simulation everywhere, Qwen4 included; `1` opts every family in.
    @Test func zeroIsOffEverywhereAndOneIsEveryFamily() {
        for off in ["0", "off", " FALSE ", "no"] {
            let setting = QwenValueCloseFastMask.setting(environment: [Self.key: off])
            #expect(setting == .off, "\(off)")
            for type in Self.qwen4 + Self.others {
                #expect(!QwenValueCloseFastMask.covers(modelType: type, setting: setting), "\(off) \(type)")
            }
        }
        for on in ["1", "on", "TRUE", "yes"] {
            let setting = QwenValueCloseFastMask.setting(environment: [Self.key: on])
            #expect(setting == .everyFamily, "\(on)")
            for type in Self.qwen4 + Self.others {
                #expect(QwenValueCloseFastMask.covers(modelType: type, setting: setting), "\(on) \(type)")
            }
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
    }

    /// Where the constraint is built, the model type decides: an A3B call frame
    /// (`auto` and forced) takes the fast mask, a Qwen 3.5 strict call keeps the
    /// full simulation, and `0` turns it off for A3B too.
    @Test func theBuildPassesTheModelType() throws {
        func a3b(forced: Bool) throws -> QwenStrictToolConstraint {
            let body = F.body(tools: ToolArgumentGrammarTests.tools,
                              choice: forced ? ToolArgumentGrammarTests.named : nil)
            guard forced else {
                return try #require(try ToolArgumentGrammarTests.constraint(body, modelType: "qwen4_moe"))
            }
            let (request, prepared) = try F.prepared(body, modelType: "qwen4_moe")
            return try #require(QwenStrictToolGrammar.forcedConstraint(prepared: prepared, request: request,
                tokenizer: F.handle, modelType: "qwen4_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
                promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
                argumentGrammar: ToolArgumentGrammarTests.on))
        }
        func qwen35() throws -> QwenStrictToolConstraint {
            let (request, prepared) = try F.prepared(F.body(tools: F.order), modelType: "qwen3_5_moe")
            return try #require(QwenStrictToolGrammar.constraint(prepared: prepared, request: request, parser: .qwen35,
                tokenizer: F.handle, modelType: "qwen3_5_moe", defaultMaxTokens: 512, stopTokenIDs: F.stops,
                promptTokens: QwenByteTestTokenizer.tokens(QwenByteTestTokenizer.prompt(thinking: false)),
                runsTokenConstraints: true, setting: .models(["qwen3_5_moe"]), argumentGrammar: .off))
        }
        func masks(_ setting: QwenValueCloseFastMask.Setting) throws -> (auto: Bool, forced: Bool, qwen35: Bool) {
            try QwenValueCloseFastMask.$override.withValue(setting) { () throws -> (Bool, Bool, Bool) in
                let auto = try a3b(forced: false).fastValueCloseMask
                let forced = try a3b(forced: true).fastValueCloseMask
                let other = try qwen35().fastValueCloseMask
                return (auto, forced, other)
            }
        }
        let unset = try masks(.defaultTypes)
        #expect(unset.auto && unset.forced && !unset.qwen35)
        let off = try masks(.off)
        #expect(!off.auto && !off.forced && !off.qwen35)
        let every = try masks(.everyFamily)
        #expect(every.auto && every.forced && every.qwen35)
    }
}

/// F32's repro on the real Qwen4-35B-A3B vocabulary (tokenizer files only; no
/// weights): times every mask of a held forced call with two and three text
/// values under value close off, on with the full simulation, and on with the
/// fast mask, and checks the fast masks equal the full ones at every step
/// and in the synthetic pending states. Run with
/// `DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR=<Qwen4-35B-A3B snapshot>` and
/// `DARKBLOOM_TEST_VALUE_CLOSE_REAL_VOCABULARY=1`: the full simulation it
/// times costs minutes of CPU in a debug build, so a full provider gate,
/// which sets the tokenizer for other suites, leaves it out.
@Suite("Qwen value close fast mask, real Qwen4 vocabulary",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"] != nil
           && ProcessInfo.processInfo.environment["DARKBLOOM_TEST_VALUE_CLOSE_REAL_VOCABULARY"] == "1"))
struct QwenValueCloseFastMaskRealVocabularyTests {
    private typealias V = QwenValueCloseTests

    static func vocabulary() async throws -> (JSONAnswerVocabulary, any MLXLMCommon.Tokenizer) {
        let directory = URL(fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"]))
        let tokenizer = try await LocalTokenizerLoader(environment: [:]).load(from: directory)
        let profile = QwenStrictToolGrammar.profile
        let vocabulary = try JSONAnswerVocabulary(tokenizer: tokenizer, profile: profile,
                                                  stopTokenIDs: Set(profile.answerEOS.map(\.id)))
        return (vocabulary, tokenizer)
    }

    struct Timing: CustomStringConvertible {
        var masks = 0, pendingMasks = 0
        var total = Duration.zero, pending = Duration.zero, worst = Duration.zero
        var description: String {
            func ms(_ d: Duration) -> String {
                String(format: "%.1f", Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) / 1e15)
            }
            return "masks=\(masks) total=\(ms(total))ms pending=\(pendingMasks) pendingTotal=\(ms(pending))ms worst=\(ms(worst))ms"
        }
    }

    /// Walks `tokens`, timing each mask; returns the masks and the timing, or nil if a token is refused.
    static func walk(_ tokens: [Int], _ grammar: QwenStrictToolConstraint) -> ([[Int]], Timing)? {
        let clock = ContinuousClock()
        var state = grammar.initialState, masks: [[Int]] = [], timing = Timing()
        for (index, token) in tokens.enumerated() {
            let pending = grammar.isPendingValueClose(state: state)
            var mask: [Int] = []
            let elapsed = clock.measure { mask = grammar.allowedTokenIDs(state: state, remainingTokens: 4_096 - index) }
            masks.append(mask)
            timing.masks += 1
            timing.total += elapsed
            timing.worst = max(timing.worst, elapsed)
            if pending {
                timing.pendingMasks += 1
                timing.pending += elapsed
            }
            guard mask.maskContains(token), let next = grammar.nextState(state: state, tokenID: token) else { return nil }
            state = next
        }
        return (masks, timing)
    }

    @Test func theReproBeforeAndAfter() async throws {
        let (vocabulary, tokenizer) = try await Self.vocabulary()
        let note = "Remember to water the plants on Tuesday and call the landlord about the heater"
        let calls = [
            ("two text values", V.frame(note: note)),
            ("three text values", V.noteOpen + note + "\n</parameter>\n" + V.ticket
                + "<parameter=tag>\nurgent\n</parameter>\n" + V.end),
        ]
        for (label, call) in calls {
            let tokens = tokenizer.encode(text: call, addSpecialTokens: false)
            let off = try QwenValueCloseFastMask.$override.withValue(.everyFamily) {
                try V.grammar(valueClose: false, choice: #"{"type":"function","function":{"name":"add_note"}}"#,
                              requiresCall: true, vocabulary: vocabulary)
            }
            let full = try QwenValueCloseFastMaskTests.grammar(fast: false, vocabulary: vocabulary, forced: true)
            let fast = try QwenValueCloseFastMaskTests.grammar(fast: true, vocabulary: vocabulary, forced: true)
            let offWalk = try #require(Self.walk(tokens, off), "\(label): value close off")
            let fullWalk = try #require(Self.walk(tokens, full), "\(label): full")
            let fastWalk = try #require(Self.walk(tokens, fast), "\(label): fast")
            #expect(fastWalk.0 == fullWalk.0, "\(label): every fast mask equals the full simulation's")
            #expect(fullWalk.1.pendingMasks > 0, "\(label): the walk reaches pending states")
            let candidates = vocabulary.pieceTokenIDs.filter {
                vocabulary.pieces[$0].contains(where: fast.valueCloseFinals.contains)
            }.count
            print("F32-REPRO \(label) tokens=\(tokens.count) vocabulary=\(vocabulary.pieceTokenIDs.count) "
                + "candidates=\(candidates)")
            print("F32-REPRO \(label) value-close-off: \(offWalk.1)")
            print("F32-REPRO \(label) value-close-on full: \(fullWalk.1)")
            print("F32-REPRO \(label) value-close-on fast: \(fastWalk.1)")
        }
    }

    /// The synthetic pending states (whitespace runs, partial `<`, `</`,
    /// `</param`, keys left or not, required given or not), as the real
    /// tokenizer spells them.
    @Test func syntheticPendingStatesMatch() async throws {
        let (vocabulary, tokenizer) = try await Self.vocabulary()
        let full = try QwenValueCloseFastMaskTests.grammar(fast: false, vocabulary: vocabulary)
        let fast = try QwenValueCloseFastMaskTests.grammar(fast: true, vocabulary: vocabulary)
        var compared = 0, pending = 0
        for prefix in QwenValueCloseFastMaskTests.pendingPrefixes() {
            var fullState = full.initialState, fastState = fast.initialState, reached = true
            for token in tokenizer.encode(text: prefix, addSpecialTokens: false) {
                guard let a = full.nextState(state: fullState, tokenID: token),
                      let b = fast.nextState(state: fastState, tokenID: token) else { reached = false; break }
                fullState = a
                fastState = b
            }
            guard reached else { continue }
            compared += 1
            if fast.isPendingValueClose(state: fastState) { pending += 1 }
            #expect(fast.allowedTokenIDs(state: fastState, remainingTokens: 100)
                    == full.allowedTokenIDs(state: fullState, remainingTokens: 100), "\(prefix.debugDescription)")
        }
        print("F32-SYNTHETIC compared=\(compared) pending=\(pending)")
        #expect(pending >= 20, "pending states compared: \(pending) of \(compared)")
    }
}
