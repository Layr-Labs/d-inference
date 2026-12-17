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
    /// `raw`: the pieces are passed as the tokens' own bytes, as the bridge
    /// passes them with `DARKBLOOM_LOGPROB_RAW_BYTES` on.
    static func entries(_ pieces: [[UInt8]], raw: Bool = true) -> [SSETokenLogprob] {
        EngineV2Translation.sseTokenLogprobs(
            pieces.indices.map { CBv2TokenLogprob(token: $0, logprob: -0.5, topLogprobs: [(token: $0, logprob: -0.5)]) },
            decodeToken: { String(decoding: pieces[$0], as: UTF8.self) },
            rawPiece: raw ? { pieces[$0] } : nil)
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
        // A whole-character token reports what it did before.
        let off = Self.entries(Self.pieces(text, cutEveryByte: false), raw: false)
        #expect(entries.map(\.bytes) == off.map(\.bytes))
        #expect(entries.map(\.token) == off.map(\.token))
    }

    /// Every byte its own token, as byte-level BPE writes rare characters.
    @Test(arguments: texts)
    func tokensCutInsideACharacterAddUpToTheText(text: String) {
        // LP-1, fixed (`DARKBLOOM_LOGPROB_RAW_BYTES`): each token reports its own bytes.
        let entries = Self.entries(Self.pieces(text, cutEveryByte: true))
        #expect(Self.rebuilt(entries) == Array(text.utf8))
        #expect(entries.allSatisfy { $0.topLogprobs.first?.bytes == $0.bytes })
        // Switched off, the decoded text's bytes: U+FFFD's for a cut token.
        let off = Self.entries(Self.pieces(text, cutEveryByte: true), raw: false)
        #expect((Self.rebuilt(off) == Array(text.utf8)) == !text.utf8.contains { $0 >= 0x80 })
    }

    @Test func theSwitchIsOnUnlessSetOffAndIsForwarded() {
        let key = LogprobRawBytes.environmentKey
        #expect(key == "DARKBLOOM_LOGPROB_RAW_BYTES")
        #expect(LogprobRawBytes.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no\n"] {
            #expect(!LogprobRawBytes.isEnabled([key: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        let fallback = LogprobRawBytes.byteFallbackEnvironmentKey
        #expect(fallback == "DARKBLOOM_LOGPROB_BYTE_FALLBACK")
        #expect(LogprobRawBytes.byteFallbackIsEnabled([:]))
        #expect(LogprobRawBytes.byteFallbackIsEnabled([key: "0"]))
        for off in ["0", "false", " OFF ", "no\n"] {
            #expect(!LogprobRawBytes.byteFallbackIsEnabled([fallback: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(fallback))
    }

    /// A piece that is not a byte-level spelling of the token's text keeps
    /// the text's bytes: an added token written literally, a SentencePiece
    /// byte fallback read without `DARKBLOOM_LOGPROB_BYTE_FALLBACK`, a
    /// SentencePiece word piece.
    @Test func aPieceThatIsNotTheTokensSpellingKeepsTheTextsBytes() {
        let spellings = ["caf\u{E9}", "<0xE4>", "\u{2581}hello", "\u{120}world"]
        let texts = ["caf\u{E9}", "\u{FFFD}", " hello", " world"]
        let entries = EngineV2Translation.sseTokenLogprobs(
            spellings.indices.map {
                CBv2TokenLogprob(token: $0, logprob: -1, topLogprobs: [(token: ($0 + 1) % spellings.count, logprob: -2)])
            },
            decodeToken: { texts[$0] },
            rawPiece: { EngineV2Translation.pieceBytes(spellings[$0], byteFallback: false) })
        #expect(entries.map(\.bytes) == texts.map { $0.utf8.map(Int.init) })
        #expect(entries.map { $0.topLogprobs.first?.bytes } == texts.indices.map { texts[($0 + 1) % texts.count].utf8.map(Int.init) })
    }

    /// Gemma's vocabulary: SentencePiece word pieces (`▁` for a space) and a
    /// `<0xNN>` byte-fallback piece for each byte it has no piece for. A
    /// byte-fallback token decodes to U+FFFD on its own and reports its byte.
    @Test(arguments: [true, false])
    func aByteFallbackPieceReportsItsByte(byteFallback: Bool) {
        let spellings = ["\u{2581}caf", "<0xC3>", "<0xA9>", "\u{2581}ok", "<0x0A>", "<0xF0>", "<0x9F>", "<0xAB>", "<0xA8>"]
        let texts = [" caf", "\u{FFFD}", "\u{FFFD}", " ok", "\n", "\u{FFFD}", "\u{FFFD}", "\u{FFFD}", "\u{FFFD}"]
        let entries = EngineV2Translation.sseTokenLogprobs(
            spellings.indices.map {
                CBv2TokenLogprob(token: $0, logprob: -1, topLogprobs: [(token: $0, logprob: -1), (token: 1, logprob: -3)])
            },
            decodeToken: { texts[$0] },
            rawPiece: { EngineV2Translation.pieceBytes(spellings[$0], byteFallback: byteFallback) })
        let rebuilt = Self.rebuilt(entries)
        if byteFallback {
            #expect(rebuilt == Array(" caf\u{E9} ok\n\u{1FAE8}".utf8))
            #expect(entries.allSatisfy { $0.topLogprobs.first?.bytes == $0.bytes })
            #expect(entries.allSatisfy { $0.topLogprobs.last?.bytes == [0xC3] })
        } else {
            #expect(entries[1].bytes == [0xEF, 0xBF, 0xBD])
            #expect(rebuilt != Array(" caf\u{E9} ok\n\u{1FAE8}".utf8))
        }
        // `token` is the decoded text either way.
        #expect(entries.map(\.token) == texts)
    }

    /// Only an exact `<0xNN>` (two hex digits) is a byte; a literal added
    /// token spelled that way keeps its text's bytes.
    @Test func onlyAnExactByteFallbackSpellingIsAByte() {
        #expect(EngineV2Translation.byteFallbackByte("<0xE4>") == 0xE4)
        #expect(EngineV2Translation.byteFallbackByte("<0xe4>") == 0xE4)
        #expect(EngineV2Translation.byteFallbackByte("<0x0A>") == 0x0A)
        for spelling in ["<0x+E>", "<0xE>", "<0xE45>", "<0xZZ>", "0xE4", "<0XE4>", "<0x E>", "\u{2581}<0xE4>"] {
            #expect(EngineV2Translation.byteFallbackByte(spelling) == nil, "\(spelling)")
        }
        let entries = EngineV2Translation.sseTokenLogprobs(
            [CBv2TokenLogprob(token: 0, logprob: -1)],
            decodeToken: { _ in "<0xE4>" },
            rawPiece: { _ in EngineV2Translation.pieceBytes("<0xE4>", byteFallback: true) })
        #expect(entries.first?.bytes == Array("<0xE4>".utf8).map(Int.init))
    }
}

/// The same with the shipped Qwen vocabulary:
/// `DARKBLOOM_TEST_QWEN_TOKENIZER_DIR=<snapshot>` (tokenizer files only).
@Suite("Token logprob bytes: real Qwen tokenizer",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN_TOKENIZER_DIR"] != nil))
struct TokenLogprobBytesRealTokenizerTests {
    @Test func theRawPiecesAndTheReportedBytesAddUpToTheText() async throws {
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
            decodeToken: { tokenizer.decode(tokenIds: [$0], skipSpecialTokens: false) },
            rawPiece: { EngineV2Translation.vocabularyPiece(tokenizer, $0, byteFallback: true) })
        #expect(entries.flatMap { ($0.bytes ?? []).map(UInt8.init) } == Array(text.utf8))
    }
}

/// The same with Gemma 4's vocabulary, whose rare characters take byte-fallback
/// pieces: `DARKBLOOM_TEST_GEMMA_TOKENIZER_DIR=<snapshot>` (tokenizer files only).
@Suite("Token logprob bytes: real Gemma tokenizer",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_GEMMA_TOKENIZER_DIR"] != nil))
struct TokenLogprobBytesGemmaTokenizerTests {
    @Test func byteFallbackTokensReportTheirBytes() async throws {
        let directory = URL(fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["DARKBLOOM_TEST_GEMMA_TOKENIZER_DIR"]))
        let tokenizer = try await LocalTokenizerLoader(environment: [:]).load(from: directory)
        let text = "\u{10FFFF} \u{20000}\u{20001} \u{A66E} \u{13000} \u{1FAE8} caf\u{E9} \u{65E5}\u{672C}\u{8A9E} plain"
        let ids = tokenizer.encode(text: text, addSpecialTokens: false)
        let byteFallbackTokens = ids.filter {
            tokenizer.convertIdToToken($0).flatMap(EngineV2Translation.byteFallbackByte) != nil
        }
        #expect(!byteFallbackTokens.isEmpty, "the text takes byte-fallback pieces")
        func rebuilt(byteFallback: Bool) -> [UInt8] {
            EngineV2Translation.sseTokenLogprobs(
                ids.map { CBv2TokenLogprob(token: $0, logprob: -0.5) },
                decodeToken: { tokenizer.decode(tokenIds: [$0], skipSpecialTokens: false) },
                rawPiece: { EngineV2Translation.vocabularyPiece(tokenizer, $0, byteFallback: byteFallback) }
            ).flatMap { ($0.bytes ?? []).map(UInt8.init) }
        }
        let on = rebuilt(byteFallback: true)
        let off = rebuilt(byteFallback: false)
        #expect(on == Array(text.utf8))
        #expect(off != Array(text.utf8))
    }
}
