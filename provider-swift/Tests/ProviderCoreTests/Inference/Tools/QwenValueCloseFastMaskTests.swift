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
    /// it given and the tag open; with every parameter given.
    static let pendingPrefixes: [String] = {
        let noteOnly = V.noteOpen + "use </parameter>"
        let ticketGiven = V.noteOpen + "a\n</parameter>\n<parameter=ticket_id>\nT-7\n</parameter>"
        let allGiven = ticketGiven + "\n<parameter=tag>\nx\n</parameter>"
        let suffixes = ["", "\n", " \t\r\n", "\n\n\n", "\n<", "\n</", "\n</f", "\n</function", "\n<p", "\n<parameter",
                        "\n</p", "\n</param", "\n</parameter", " </parameter>", "\n</parameter>\n", "<", "</"]
        return [noteOnly, ticketGiven, allGiven].flatMap { base in suffixes.map { base + $0 } }
    }()

    static func grammar(fast: Bool, vocabulary: JSONAnswerVocabulary, forced: Bool = false) throws
        -> QwenStrictToolConstraint {
        try QwenValueCloseFastMask.$override.withValue(fast) {
            try V.grammar(valueClose: true,
                          choice: forced ? #"{"type":"function","function":{"name":"add_note"}}"# : nil,
                          requiresCall: forced, vocabulary: vocabulary)
        }
    }

    @Test(arguments: [true, false])
    func pendingMasksMatchTheSimulation(fast: Bool) throws {
        let vocabulary = try V.vocabulary()
        let grammar = try Self.grammar(fast: fast, vocabulary: vocabulary)
        #expect(grammar.fastValueCloseMask == fast)
        var pending = 0
        for prefix in Self.pendingPrefixes {
            // A prefix the grammar refuses (a key no longer open) reaches no state.
            guard let state = F.walk(prefix, grammar) else { continue }
            if grammar.isPendingValueClose(state: state) { pending += 1 }
            #expect(QwenStrictToolWholeAnswerTests.maskMatchesSimulation(grammar, vocabulary, state: state),
                    "\(prefix.debugDescription)")
        }
        #expect(pending >= 30, "pending states reached: \(pending)")
    }

    /// Random values built from the fragments the watch reacts to: the fast and
    /// full grammars agree on every mask and every transition, step by step.
    @Test func randomValuesKeepEveryMaskAndTransition() throws {
        let vocabulary = try V.vocabulary()
        let fast = try Self.grammar(fast: true, vocabulary: vocabulary)
        let full = try Self.grammar(fast: false, vocabulary: vocabulary)
        let fragments = ["</parameter>", "<parameter=", "</function>", "<parameter=ticket_id>", "<parameter=tag>",
                         "\n", " ", "\t", "\r", "<", "</", "=", ">", "a", "x", "</p", "aram", "eter>", "\u{0B}",
                         "</tool_call>", "<pizza>", "é"]
        var generator = SystemRandomNumberGenerator()
        var pending = 0, steps = 0
        for _ in 0..<300 {
            let value = (0..<Int.random(in: 1...12, using: &generator))
                .map { _ in fragments.randomElement(using: &generator)! }.joined()
            let text = V.noteOpen + value + "\n</parameter>\n" + V.ticket + V.end
            var fastState = fast.initialState, fullState = full.initialState
            for token in QwenByteTestTokenizer.tokens(text) {
                let fastMask = fast.allowedTokenIDs(state: fastState, remainingTokens: 1_000)
                let fullMask = full.allowedTokenIDs(state: fullState, remainingTokens: 1_000)
                #expect(fastMask == fullMask, "\(value.debugDescription)")
                if fast.isPendingValueClose(state: fastState) { pending += 1 }
                steps += 1
                let fastNext = fast.nextState(state: fastState, tokenID: token)
                let fullNext = full.nextState(state: fullState, tokenID: token)
                #expect((fastNext == nil) == (fullNext == nil), "\(value.debugDescription)")
                guard let fastNext, let fullNext else { break }
                fastState = fastNext
                fullState = fullNext
            }
        }
        #expect(pending > 300, "pending states: \(pending) of \(steps) steps")
    }

    /// The finals: `=` and `>` of the continuations and each watched marker's
    /// last byte; a bare frame's `</function>` adds nothing new.
    @Test func theFinalsAreTheContinuationsAndTheMarkers() throws {
        let grammar = try Self.grammar(fast: true, vocabulary: try V.vocabulary())
        #expect(grammar.valueCloseFinals == [UInt8(ascii: "="), UInt8(ascii: ">")])
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        #expect(QwenValueCloseFastMask.isEnabled([:]))
        #expect(QwenValueCloseFastMask.isEnabled([QwenValueCloseFastMask.environmentKey: "1"]))
        for off in ["0", "off", " FALSE ", "no"] {
            #expect(!QwenValueCloseFastMask.isEnabled([QwenValueCloseFastMask.environmentKey: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(QwenValueCloseFastMask.environmentKey))
    }
}

/// F32's repro on the real Qwen4-35B-A3B vocabulary (tokenizer files only; no
/// weights): times every mask of a held forced call with two and three text
/// values under value close off, on with the full simulation, and on with the
/// fast mask, and checks the fast masks equal the full ones at every step
/// and in the synthetic pending states. Run with
/// `DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR=<Qwen4-35B-A3B snapshot>`.
@Suite("Qwen value close fast mask, real Qwen4 vocabulary",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"] != nil))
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
            let off = try QwenValueCloseFastMask.$override.withValue(true) {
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
        for prefix in QwenValueCloseFastMaskTests.pendingPrefixes {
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
