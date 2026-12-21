// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// `DARKBLOOM_REASONING_TOKENS_FROM_IDS` (TESTAUDIT UD-1): on the coordinator
/// relay, a Qwen4 response's `completion_tokens_details.reasoning_tokens` is
/// the count of the generated token ids inside its thought (`<think>` …
/// `</think>`, the markers excluded), visible or withheld, counted by the
/// bridge (`ReasoningSpanCounter`), for Qwen4-35B-A3B (`qwen4_moe`,
/// `qwen4_moe_text`). Before, the relay re-tokenized the
/// reasoning text. That is exact for canonical generations but counts short
/// when the model sampled a non-canonical split (`\n`,`\n` for `\n\n`, or
/// `D`+`raft` for `Draft`: 12 tokens re-encoded as 10). Qwen4's streaming think
/// parser does not trim, so the thought's tokens are exactly its reasoning.
/// Other families keep the re-tokenization. Off (`0`, `false`, `no`, `off`):
/// the re-tokenization for Qwen4 too. On by default; read once per process;
/// the LaunchAgent forwards it.
enum ReasoningTokensFromIDs {
    static let environmentKey = "DARKBLOOM_REASONING_TOKENS_FROM_IDS"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    /// The model types whose reasoning is exactly the generated tokens inside
    /// the thought: Qwen4-35B-A3B's (`ToolArgumentGrammar.defaultModelTypes`).
    /// Flash-Next (`qwen4_exp`) re-tokenizes, as in build 21.
    static let modelTypes: Set<String> = ToolArgumentGrammar.defaultModelTypes

    /// The count to report for `modelType`, or nil to re-tokenize.
    static func count(modelType: String?, signal: EngineV2RequestUsageSignal?) -> Int? {
        guard enabled, let modelType, modelTypes.contains(modelType) else { return nil }
        return signal?.reasoningSpanTokens
    }
}

/// Counts the generated tokens inside a thought: the ids after `<think>` (or
/// from the start, when the prompt leaves a thought open) up to `</think>`,
/// both markers excluded, and no stop token. As the native channel splitter
/// reads the text (`NativeChannelSplitter`), a `<think>` opens a thought only
/// before any answer token (framing whitespace and a stray `</think>` aside)
/// or after a thought that opened; one that follows answer text with no
/// thought opened is answer text, and so is every later marker.
struct ReasoningSpanCounter: Sendable, Equatable {
    let open: Int
    let close: Int
    private(set) var inside: Bool
    private(set) var count = 0
    /// The prompt left a thought open, or the output opened one.
    private var thoughtOpened: Bool
    /// An answer token other than framing whitespace came before any thought.
    private var answerStarted = false
    /// A `<think>` came after answer text with no thought opened: no marker
    /// opens or closes a thought for the rest of the output.
    private var markersAreText = false

    /// Nil when the vocabulary has no atomic `<think>` and `</think>`.
    init?(tokenizer: any MLXLMCommon.Tokenizer, promptTokens: [Int]) {
        guard let open = tokenizer.convertTokenToId("<think>"), let close = tokenizer.convertTokenToId("</think>"),
              open != close else { return nil }
        self.init(open: open, close: close, promptTokens: promptTokens)
    }

    /// The prompt's last thought marker decides whether generation starts
    /// inside a thought (Qwen4's template ends a thinking prompt with `<think>`,
    /// and a thinking-off prompt with an empty closed one).
    init(open: Int, close: Int, promptTokens: [Int]) {
        self.open = open
        self.close = close
        inside = promptTokens.last { $0 == open || $0 == close } == open
        thoughtOpened = inside
    }

    /// `isFraming`: whether a token's text is framing whitespace alone; asked
    /// only until a thought opens or an answer token comes.
    mutating func observe(_ tokens: [Int], stopTokenIds: Set<Int>, isFraming: (Int) -> Bool) {
        for token in tokens {
            if inside {
                if token == close {
                    inside = false
                } else if !stopTokenIds.contains(token) {
                    count += 1
                }
            } else if token == open, !markersAreText {
                if answerStarted, !thoughtOpened {
                    markersAreText = true
                } else {
                    inside = true
                    thoughtOpened = true
                }
            } else if !thoughtOpened, !answerStarted, token != close, !stopTokenIds.contains(token),
                !isFraming(token) {
                answerStarted = true
            }
        }
    }
}
