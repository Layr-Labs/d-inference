// Copyright © 2026 Eigen Labs.

import Foundation
import Hub
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// A connected provider builds its tokenizer from captured bytes, the local server from the files. Both must hold every
/// vocabulary entry as the file spells it.
@Suite("Local tokenizer captured vocabulary")
struct LocalTokenizerCapturedVocabularyTests {
    /// Raw and escaped U+FEFF, look-alikes, a private-use character, and an escaped backslash before `ufeff`.
    private static let vocabulary = """
        "<unk>": 0, "#": 1, "\u{FEFF}#": 2, "\u{FEFF}": 3, "\\uFEFF//": 4, "//": 5, "\u{E000}": 6, "\\ue001": 7,
        "\u{E9}": 8, "e\u{301}": 9, "\\\\ufeff": 10, "x": 11, " ": 12, "\u{FEFF}\u{FEFF}": 13, "\\\\\\ufeff": 14
        """
    private static let expected = [
        "<unk>", "#", "\u{FEFF}#", "\u{FEFF}", "\u{FEFF}//", "//", "\u{E000}", "\u{E001}", "\u{E9}", "e\u{301}",
        "\\ufeff", "x", " ", "\u{FEFF}\u{FEFF}", "\\\u{FEFF}",
    ]
    static let texts = [
        "# Title\n\nSome text.", "## Section\n- item", "def f():\n    # add one\n    return x+1  # done",
        "C# and F# are languages. Issue #42.", "#!/bin/bash\n#include <stdio.h>", "plain words, no mark",
        "\u{FEFF}using System; <?php // x",
    ]

    @Test("Every entry survives, with U+FEFF raw or escaped")
    func everyEntry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("captured-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, text) in [
            ("config.json", #"{"model_type": "gemma4"}"#),
            ("tokenizer_config.json", #"{"tokenizer_class": "GemmaTokenizer", "unk_token": "<unk>"}"#),
            ("tokenizer.json", """
                {"model": {"type": "BPE", "vocab": {\(Self.vocabulary)}, "merges": [["\u{FEFF}", "#"], ["\\ufeff", "\\uFEFF"]], "unk_token": "<unk>"},
                 "decoder": {"type": "Fuse"}}
                """),
        ] { try Data(text.utf8).write(to: directory.appendingPathComponent(name)) }
        for tokenizer in try await Self.load(directory) {
            for (id, spelling) in Self.expected.enumerated() {
                #expect(tokenizer.convertIdToToken(id).map { Array($0.utf8) } == Array(spelling.utf8), "id \(id)")
                #expect(tokenizer.convertTokenToId(spelling) == id, "id \(id)")
            }
            #expect(tokenizer.decode(tokenIds: [11, 1, 12, 1], skipSpecialTokens: false) == "x# #")
            // The merge rules hold it too: without them "\u{FEFF}#" stays two tokens, and "#" is never another one.
            for (text, ids) in [("x#", [11, 1]), ("\u{FEFF}#", [2]), ("\u{FEFF}\u{FEFF}", [13]), ("\u{FEFF}x", [3, 11])] {
                #expect(tokenizer.encode(text: text, addSpecialTokens: false) == ids, "\(text.debugDescription)")
            }
        }
    }

    @Test("What was refused is still refused, what was read is still read")
    func otherFiles() throws {
        let tails: [[UInt8]] = [[0xEF, 0x3B, 0x3F], [0xEF, 0xBB, 0x3F], [0xEE, 0x80, 0x22], [0xEF, 0xBB]]
        for tail in tails {
            for start in [#"{"a": ""#, "{\"\u{FEFF}\": 1, \"a\": \""] {
                let broken = Data(Array(start.utf8) + tail + Array("\"}".utf8))
                #expect(throws: (any Error).self, "\(tail)") { try CapturedTokenizerJSON.object(broken) }
            }
        }
        let marked = Data([0xEF, 0xBB, 0xBF])
        #expect(try CapturedTokenizerJSON.object(marked + Data(#"{"a": "b"}"#.utf8))?["a"] as? String == "b")
        let both = try #require(try CapturedTokenizerJSON.object(marked + Data("{\"\u{FEFF}#\": 1, \"#\": 2}".utf8)))
        // Compared by code unit: a literal converted to NSString loses the mark itself.
        #expect(Dictionary(uniqueKeysWithValues: both.map { (Array(($0.key as String).utf16), $0.value as? Int) })
            == [[0xFEFF, 0x23]: 1, [0x23]: 2])
        #expect(try CapturedTokenizerJSON.object(Data("[1]".utf8)) == nil)
        #expect(throws: (any Error).self) { try CapturedTokenizerJSON.object(Data(#"{"a": "#.utf8)) }
        let object = try #require(try CapturedTokenizerJSON.object(Data(#"{"a": ["\ue000", 1.5, true, null]}"#.utf8)))
        #expect((object["a"] as? [Any])?.first as? String == "\u{E000}")
    }

    /// Real tokenizers, each folder with its `config.json`: `DARKBLOOM_TEST_TOKENIZER_DIRS=<folder>[:<folder>…]`.
    @Test("Real tokenizers hold every entry of their file on both paths", .enabled(if: !Self.folders.isEmpty))
    func realFiles() async throws {
        for folder in Self.folders {
            let tokenizers = try await Self.load(folder)
            // Everything in the file, merge rules in order included, as the local server's parser reads it.
            let parsed = try #require(try CapturedTokenizerJSON.object(
                Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))))
            let same = try await Config(parsed) == LanguageModelConfigurationFromHub(modelFolder: folder).tokenizerData
            let file = try #require(OrderedVocabulary(folder.appendingPathComponent("tokenizer.json")), "\(folder.path)")
            var wrong = [0, 0]
            for (index, tokenizer) in tokenizers.enumerated() {
                for (id, spelling) in file.entries where tokenizer.convertIdToToken(id).map({ Array($0.utf8) }) != spelling {
                    wrong[index] += 1
                }
            }
            var texts = 0
            for text in Self.texts {
                let ids = tokenizers.map { $0.encode(text: text, addSpecialTokens: false) }
                let read = tokenizers.map { $0.decode(tokenIds: ids[0], skipSpecialTokens: false) }
                if ids[0] != ids[1] || read[0] != read[1] { texts += 1 }
            }
            print("TOKENIZER \(folder.lastPathComponent): entries \(file.entries.count), wrong from files \(wrong[0]),",
                  "wrong captured \(wrong[1]), whole file the same \(same), texts that differ \(texts) of \(Self.texts.count)")
            #expect(same, "\(folder.path)")
            #expect(wrong == [0, 0], "\(folder.path)")
            #expect(texts == 0, "\(folder.path)")
        }
    }

    /// The rules of a JSON answer need every entry. A build that fails is not cached, so each request repeated it.
    @Test("Gemma's JSON rules are built once on the captured path", .enabled(if: Self.gemma != nil))
    func gemmaJSONRules() async throws {
        let folder = try #require(Self.gemma)
        let captured = try VerifiedModelArtifacts.capture(from: folder)
        let handle = TokenizerHandle.serving(
            try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true).load(from: folder),
            modelType: "gemma4", modelDirectory: folder, verifiedArtifacts: captured)
        #expect(handle.toolConstraintContractVerified)
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(#"""
            {"model": "gemma-4", "messages": [{"role": "user", "content": "Give one pair."}], "max_tokens": 64,
             "reasoning_parser": "gemma4", "response_format": {"type": "json_schema", "json_schema": {"name": "pair",
             "schema": {"type": "object", "properties": {"a": {"type": "string"}}, "required": ["a"], "additionalProperties": false}}}}
            """#.utf8))
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        let prompt = handle.inner.encode(
            text: "<|turn>user\nGive one pair.<turn|>\n<|turn>model\n<|channel>thought\n<channel|>", addSpecialTokens: false)
        var seconds: [Double] = []
        for _ in 0 ..< 5 {
            let start = ContinuousClock.now
            let rules = try ToolConstraintFactory.make(
                prepared: prepared, request: request, tokenizer: handle,
                modelContext: .init(modelId: "gemma-4", modelType: "gemma4"), defaultMaxTokens: 64,
                stopTokenIDs: [1, 50, 106], nativePromptTokens: prompt, cacheScope: "tenant")
            let time = (ContinuousClock.now - start).components
            seconds.append(Double(time.seconds) + Double(time.attoseconds) / 1e18)
            #expect(rules is GemmaJSONAnswerConstraint)
        }
        print("JSON RULES, seconds per request:", seconds.map { String(format: "%.3f", $0) }.joined(separator: " "))
        #expect(seconds.dropFirst().allSatisfy { $0 < seconds[0] / 4 }, "\(seconds)")
    }

    private static let folders = (ProcessInfo.processInfo.environment["DARKBLOOM_TEST_TOKENIZER_DIRS"] ?? "")
        .split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
    private static let gemma = folders.first {
        ModelScanner.parseConfigJSON(at: $0.appendingPathComponent("config.json")).modelType == "gemma4"
    }

    /// From the files, as the local server loads, then from captured bytes, as a connected provider does.
    private static func load(_ folder: URL) async throws -> [any MLXLMCommon.Tokenizer] {
        let captured = try VerifiedModelArtifacts.capture(from: folder)
        return [
            try await LocalTokenizerLoader().load(from: folder),
            try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true).load(from: folder),
        ]
    }
}

/// The spelling of every id, read from `vocabulary.tsv` beside a tokenizer (`<id>\t<UTF-8 as hex>` a line), which a
/// parser other than ours writes: `python3 -c` over `model.vocab` and `added_tokens`.
private struct OrderedVocabulary {
    let entries: [Int: [UInt8]]

    init?(_ tokenizer: URL) {
        let list = tokenizer.deletingLastPathComponent().appendingPathComponent("vocabulary.tsv")
        guard let text = try? String(contentsOf: list, encoding: .utf8) else { return nil }
        var entries: [Int: [UInt8]] = [:]
        for line in text.utf8.split(separator: UInt8(ascii: "\n")) {
            let parts = line.split(separator: UInt8(ascii: "\t"), omittingEmptySubsequences: false)
            guard parts.count == 2, let id = Int(String(decoding: parts[0], as: UTF8.self)) else { return nil }
            let hex = Array(parts[1])
            entries[id] = stride(from: 0, to: hex.count, by: 2).compactMap {
                UInt8(String(decoding: hex[$0 ..< $0 + 2], as: UTF8.self), radix: 16)
            }
        }
        self.entries = entries
    }
}
