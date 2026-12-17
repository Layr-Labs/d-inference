// Copyright © 2026 Eigen Labs.
import Foundation
import Hub
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B serves from Qwen's compat `tokenizer.json` and
/// `chat_template.jinja`; its remote-code class name is read as the BPE model
/// `tokenizer.json` holds, in memory, and a snapshot without the two files
/// fails closed with a clear error.
@Suite("Qwen4-35B-A3B compat tokenizer")
struct Qwen4CompatTokenizerTests {
    @Test func remoteCodeClassReadsAsBPEOnlyForQwen4MoE() {
        let published = Config([
            "tokenizer_class": Config("Qwen4Tokenizer"), "eos_token": Config("<|im_end|>"),
        ] as [BinaryDistinctString: Config])
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            let resolved = Qwen4CompatTokenizer.resolvingTokenizerClass(published, modelType: type)
            #expect(resolved.dictionary()?["tokenizer_class"]?.string() == "Qwen2Tokenizer")
            #expect(resolved.dictionary()?["eos_token"]?.string() == "<|im_end|>")
        }
        for type in [nil, "qwen4_exp", "qwen3_5_moe", "QWEN4_MOE"] as [String?] {
            let unchanged = Qwen4CompatTokenizer.resolvingTokenizerClass(published, modelType: type)
            #expect(unchanged.dictionary()?["tokenizer_class"]?.string() == "Qwen4Tokenizer")
        }
        let other = Config(["tokenizer_class": Config("TokenizersBackend")] as [BinaryDistinctString: Config])
        #expect(Qwen4CompatTokenizer.resolvingTokenizerClass(other, modelType: "qwen4_moe")
            .dictionary()?["tokenizer_class"]?.string() == "TokenizersBackend")
    }

    @Test func missingCompatFilesFailClosedBeforeTheTokenizerLoads() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen4-moe-tokenizer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"model_type":"qwen4_moe"}"#.utf8).write(to: root.appendingPathComponent("config.json"))
        // The oQ4e snapshot as published: remote-code tokenizer files only.
        try Data(#"{"tokenizer_class":"Qwen4Tokenizer"}"#.utf8)
            .write(to: root.appendingPathComponent("tokenizer_config.json"))
        try Data("rank".utf8).write(to: root.appendingPathComponent("tiktoken.model"))
        #expect(Qwen4CompatTokenizer.missingFiles(in: root, modelType: "qwen4_moe")
            == ["tokenizer.json", "chat_template.jinja"])
        await #expect(throws: Qwen4CompatTokenizer.Failure.missingCompatFiles(
            ["tokenizer.json", "chat_template.jinja"])) {
            _ = try await LocalTokenizerLoader(environment: [:]).load(from: root)
        }
        let message = Qwen4CompatTokenizer.Failure.missingCompatFiles(["tokenizer.json"]).errorDescription ?? ""
        #expect(message.contains("tokenizer.json") && message.contains("tokenizer-compat"))
        // An empty file is missing too; another type needs neither file.
        try Data().write(to: root.appendingPathComponent("tokenizer.json"))
        try Data("{{ messages }}".utf8).write(to: root.appendingPathComponent("chat_template.jinja"))
        #expect(Qwen4CompatTokenizer.missingFiles(in: root, modelType: "qwen4_moe") == ["tokenizer.json"])
        #expect(Qwen4CompatTokenizer.missingFiles(in: root, modelType: "qwen4_exp").isEmpty)
    }
}
