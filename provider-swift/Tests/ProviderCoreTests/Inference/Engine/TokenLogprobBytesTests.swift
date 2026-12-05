// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A token's `logprobs` entry carries the token's own `bytes`, so a client can
/// rebuild the answer from them (OpenAI's contract; OpenRouter's A8). Byte-level
/// BPE cuts a multi-byte character across tokens, and such a token's bytes are
/// not UTF-8 on their own. `EngineV2Translation.sseTokenLogprobs` reads `bytes`
/// back from the token's decoded string. A `String` holds only whole
/// characters, so a cut token reports the bytes of whatever stood in for it
/// (U+FFFD) instead of its own (LP-1). The vocabulary's raw pieces
/// (`ByteLevelBPE.bytes`) are the token's own bytes.
@Suite("Token logprobs carry each token's own bytes")
struct TokenLogprobBytesTests {
    static let texts = [
        "plain ascii", "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F469}\u{200D}\u{1F4BB} ok",
        "\u{1F1FA}\u{1F1F8}", "a\u{2028}b", "\u{10FFFF}",
    ]

    /// The engine's view of byte-level BPE: token `i` is the piece `pieces[i]`
    /// of the text's UTF-8, and decoding one token yields only whole characters.
    static func entries(_ pieces: [[UInt8]]) -> [SSETokenLogprob] {
        EngineV2Translation.sseTokenLogprobs(
            pieces.indices.map { CBv2TokenLogprob(token: $0, logprob: -0.5, topLogprobs: [(token: $0, logprob: -0.5)]) },
            decodeToken: { String(decoding: pieces[$0], as: UTF8.self) })
    }

    static func pieces(_ text: String, cutEveryByte: Bool) -> [[UInt8]] {
        if cutEveryByte { return text.utf8.map { [$0] } }
        return text.unicodeScalars.map { Array(String($0).utf8) }
    }

    static func rebuilt(_ entries: [SSETokenLogprob]) -> [UInt8] {
        entries.flatMap { ($0.bytes ?? []).map(UInt8.init) }
    }

    @Test(arguments: texts)
    func tokensCutBetweenCharactersAddUpToTheText(text: String) {
        let entries = Self.entries(Self.pieces(text, cutEveryByte: false))
        #expect(Self.rebuilt(entries) == Array(text.utf8))
        #expect(entries.allSatisfy { $0.topLogprobs.first?.bytes == $0.bytes })
    }

    /// Every byte its own token, as byte-level BPE writes rare characters.
    @Test(arguments: texts)
    func tokensCutInsideACharacterAddUpToTheText(text: String) {
        let entries = Self.entries(Self.pieces(text, cutEveryByte: true))
        withKnownIssue("LP-1: a token that cuts a character reports a replacement's bytes") {
            #expect(Self.rebuilt(entries) == Array(text.utf8))
        } when: { text.utf8.contains { $0 >= 0x80 } }
    }
}

/// The same with the shipped Qwen vocabulary:
/// `DARKBLOOM_TEST_QWEN_TOKENIZER_DIR=<snapshot>` (tokenizer files only).
@Suite("Token logprob bytes: real Qwen tokenizer",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN_TOKENIZER_DIR"] != nil))
struct TokenLogprobBytesRealTokenizerTests {
    @Test func theRawPiecesAddUpToTheTextAndTheReportedBytesDoNot() async throws {
        let directory = URL(fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN_TOKENIZER_DIR"]))
        let tokenizer = try await LocalTokenizerLoader(environment: [:]).load(from: directory)
        let text = "\u{65E5}\u{672C}\u{8A9E} caf\u{E9} \u{1F469}\u{200D}\u{1F4BB} \u{10FFFF} \u{1F1FA}\u{1F1F8} plain"
        let ids = tokenizer.encode(text: text, addSpecialTokens: false)
        let raw = try ids.flatMap { id in
            try #require(tokenizer.convertIdToToken(id).flatMap(ByteLevelBPE.bytes), "token \(id)")
        }
        #expect(raw == Array(text.utf8), "the vocabulary's raw pieces are the text's bytes")
        let entries = EngineV2Translation.sseTokenLogprobs(
            ids.map { CBv2TokenLogprob(token: $0, logprob: -0.5) },
            decodeToken: { tokenizer.decode(tokenIds: [$0], skipSpecialTokens: false) })
        withKnownIssue("LP-1: tokens that cut a character report a replacement's bytes") {
            #expect(entries.flatMap { ($0.bytes ?? []).map(UInt8.init) } == Array(text.utf8))
        }
    }
}
