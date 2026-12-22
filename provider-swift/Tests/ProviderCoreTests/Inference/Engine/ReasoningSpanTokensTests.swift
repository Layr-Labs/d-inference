// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Qwen4's `reasoning_tokens` is the count of the thought's generated token ids
/// (`ReasoningSpanCounter`, `ReasoningTokensFromIDs`, TESTAUDIT UD-1), not a
/// re-tokenization of its text, which counts short when the model sampled a
/// non-canonical split.
@Suite("Reasoning tokens: the thought's generated token ids")
struct ReasoningSpanTokensTests {
    static let open = 248_068, close = 248_069, endOfTurn = 248_046
    /// Every token here is answer text, never framing whitespace.
    static func neverFraming(_ token: Int) -> Bool { false }

    @Test func aThinkingPromptCountsEveryTokenUpToTheClose() {
        var counter = ReasoningSpanCounter(open: Self.open, close: Self.close, promptTokens: [1, 2, Self.open])
        #expect(counter.inside)
        counter.observe([10, 11], stopTokenIds: [], isFraming: Self.neverFraming)
        counter.observe([12, Self.close, 13, 14], stopTokenIds: [], isFraming: Self.neverFraming)
        counter.observe([15, Self.endOfTurn], stopTokenIds: [Self.endOfTurn], isFraming: Self.neverFraming)
        #expect(counter.count == 3 && !counter.inside)
    }

    @Test func aThinkingOffPromptCountsOnlyAThoughtItOpens() {
        // Qwen4's template closes an empty thought when thinking is off.
        let prompt = [1, Self.open, 198, Self.close, 271]
        var off = ReasoningSpanCounter(open: Self.open, close: Self.close, promptTokens: prompt)
        #expect(!off.inside)
        off.observe([20, 21, Self.endOfTurn], stopTokenIds: [Self.endOfTurn], isFraming: Self.neverFraming)
        #expect(off.count == 0)
        // An earlier turn's closed thought does not open this one; a thought the model opens does.
        var opened = ReasoningSpanCounter(open: Self.open, close: Self.close, promptTokens: prompt)
        opened.observe([Self.open, 30, 31, Self.close, 32], stopTokenIds: [], isFraming: Self.neverFraming)
        #expect(opened.count == 2)
    }

    /// Cut inside the thought (a length finish): every generated token so far, no stop token.
    @Test func aThoughtCutShortCountsWhatWasGenerated() {
        var counter = ReasoningSpanCounter(open: Self.open, close: Self.close, promptTokens: [Self.open])
        counter.observe([40, 41, 42, Self.endOfTurn], stopTokenIds: [Self.endOfTurn], isFraming: Self.neverFraming)
        #expect(counter.count == 3 && counter.inside)
    }

    @Test func onlyQwen4UsesTheCountAndTheSwitchTurnsItOff() {
        let signal = EngineV2RequestUsageSignal()
        signal.record(reasoningSpanTokens: 12)
        let qwen4 = ReasoningTokensFromIDs.$override.withValue(true) {
            ReasoningTokensFromIDs.count(modelType: "qwen4_moe", signal: signal)
        }
        #expect(qwen4 == 12)
        let other = ReasoningTokensFromIDs.$override.withValue(true) {
            ReasoningTokensFromIDs.count(modelType: "qwen3_5_moe", signal: signal)
        }
        #expect(other == nil, "other families re-tokenize")
        let off = ReasoningTokensFromIDs.$override.withValue(false) {
            ReasoningTokensFromIDs.count(modelType: "qwen4_moe", signal: signal)
        }
        #expect(off == nil)
        let uncounted = ReasoningTokensFromIDs.$override.withValue(true) {
            ReasoningTokensFromIDs.count(modelType: "qwen4_moe", signal: EngineV2RequestUsageSignal())
        }
        #expect(uncounted == nil, "a request the bridge did not count re-tokenizes")
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = ReasoningTokensFromIDs.environmentKey
        #expect(key == "DARKBLOOM_REASONING_TOKENS_FROM_IDS")
        #expect(ReasoningTokensFromIDs.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ReasoningTokensFromIDs.isEnabled([key: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}

/// With the shipped Qwen4 vocabulary: a sampled non-canonical split (`\n`,`\n`
/// for `\n\n`; `D`+`raft` for `Draft`) re-encodes shorter, the ids do not.
/// `DARKBLOOM_TEST_QWEN_TOKENIZER_DIR=<snapshot>` (tokenizer files only).
@Suite("Reasoning tokens: real Qwen4 tokenizer",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN_TOKENIZER_DIR"] != nil))
struct ReasoningSpanTokensQwenTokenizerTests {
    @Test func aNonCanonicalSplitIsCountedByItsIds() async throws {
        let directory = URL(fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN_TOKENIZER_DIR"]))
        let tokenizer = try await LocalTokenizerLoader(environment: [:]).load(from: directory)
        let open = try #require(tokenizer.convertTokenToId("<think>"))
        let close = try #require(tokenizer.convertTokenToId("</think>"))
        let pieces = ["Let me think.", "\n", "\n", "D", "raft", " it."]
        let thought = pieces.flatMap { tokenizer.encode(text: $0, addSpecialTokens: false) }
        let text = tokenizer.decode(tokenIds: thought, skipSpecialTokens: false)
        #expect(text == "Let me think.\n\nDraft it.")
        let reencoded = tokenizer.encode(text: text, addSpecialTokens: false).count
        #expect(reencoded < thought.count, "the text re-encodes canonically, shorter")
        var counter = try #require(ReasoningSpanCounter(tokenizer: tokenizer, promptTokens: [open]))
        counter.observe(thought + [close] + tokenizer.encode(text: "Answer.", addSpecialTokens: false),
            stopTokenIds: [], isFraming: ReasoningSpanTokensTests.neverFraming)
        #expect(counter.count == thought.count)
        #expect(counter.open == open && counter.close == close)
    }
}
