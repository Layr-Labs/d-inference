// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// Captured tokenizer artifacts must preserve the runtime's exact chat-template precedence:
/// `chat_template.jinja` -> `chat_template.json` -> inline `tokenizer_config.json`, while
/// rejecting malformed sidecars and ignoring post-capture mutations on disk.
@Suite("Local tokenizer verified artifact chat templates")
struct LocalTokenizerVerifiedArtifactsTests {
    private static let templateA = "{% for m in messages %}A:{{ m['content'] }}{% endfor %}"
    private static let templateB = "{% for m in messages %}B:{{ m['content'] }}{% endfor %}"
    private static let templateC = "{% for m in messages %}C:{{ m['content'] }}{% endfor %}"
    private static let sampleMessages: [[String: any Sendable]] = [["role": "user", "content": "hi"]]

    private func makeFixtureDirectory(
        inlineTemplate: String? = nil,
        jsonSidecar: Any? = nil,
        rawJSONSidecar: Data? = nil,
        jinjaTemplate: String? = nil
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verified-chat-template-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        try JSONSerialization.data(withJSONObject: ["model_type": "gemma4"]).write(
            to: directory.appendingPathComponent("config.json"))

        var tokenizerConfig: [String: Any] = [
            "tokenizer_class": "GemmaTokenizer",
            "processor_class": "Gemma4Processor",
            "unk_token": "<unk>",
        ]
        if let inlineTemplate {
            tokenizerConfig["chat_template"] = inlineTemplate
        }
        try JSONSerialization.data(withJSONObject: tokenizerConfig).write(
            to: directory.appendingPathComponent("tokenizer_config.json"))

        var vocabulary: [String: Int] = ["<unk>": 0]
        for value in 32...126 {
            vocabulary[String(UnicodeScalar(value)!)] = value - 31
        }
        let tokenizerData: [String: Any] = [
            "model": ["type": "BPE", "vocab": vocabulary, "merges": [String](), "unk_token": "<unk>"],
            "decoder": ["type": "Fuse"],
        ]
        try JSONSerialization.data(withJSONObject: tokenizerData).write(
            to: directory.appendingPathComponent("tokenizer.json"))

        if let rawJSONSidecar {
            try rawJSONSidecar.write(to: directory.appendingPathComponent("chat_template.json"))
        } else if let jsonSidecar {
            try JSONSerialization.data(withJSONObject: jsonSidecar).write(
                to: directory.appendingPathComponent("chat_template.json"))
        }
        if let jinjaTemplate {
            try Data(jinjaTemplate.utf8).write(to: directory.appendingPathComponent("chat_template.jinja"))
        }
        return directory
    }

    private func render(_ tokenizer: any MLXLMCommon.Tokenizer) throws -> String {
        let tokens = try tokenizer.applyChatTemplate(
            messages: Self.sampleMessages, tools: nil, additionalContext: nil)
        return tokenizer.decode(tokenIds: tokens, skipSpecialTokens: false)
    }

    @Test("chat_template.json is used when tokenizer_config.json has no inline template")
    func jsonSidecarWithoutInlineTemplate() async throws {
        let directory = try makeFixtureDirectory(jsonSidecar: ["chat_template": Self.templateA])
        defer { try? FileManager.default.removeItem(at: directory) }

        let unverified = try await LocalTokenizerLoader().load(from: directory)
        let captured = try VerifiedModelArtifacts.capture(from: directory)
        let verified = try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true)
            .load(from: directory)

        let unverifiedText = try render(unverified)
        let verifiedText = try render(verified)
        #expect(unverifiedText == "A:hi")
        #expect(verifiedText == unverifiedText)
    }

    @Test("chat_template.json overrides inline tokenizer_config.json chat_template")
    func jsonSidecarOverridesInlineTemplate() async throws {
        let directory = try makeFixtureDirectory(
            inlineTemplate: Self.templateB,
            jsonSidecar: ["chat_template": Self.templateA])
        defer { try? FileManager.default.removeItem(at: directory) }

        let unverified = try await LocalTokenizerLoader().load(from: directory)
        let captured = try VerifiedModelArtifacts.capture(from: directory)
        let verified = try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true)
            .load(from: directory)

        let unverifiedText = try render(unverified)
        let verifiedText = try render(verified)
        #expect(unverifiedText == "A:hi")
        #expect(verifiedText == unverifiedText)
    }

    @Test("chat_template.jinja overrides chat_template.json and inline tokenizer_config.json")
    func jinjaOverridesJSONSidecarAndInlineTemplate() async throws {
        let directory = try makeFixtureDirectory(
            inlineTemplate: Self.templateB,
            jsonSidecar: ["chat_template": Self.templateA],
            jinjaTemplate: Self.templateC)
        defer { try? FileManager.default.removeItem(at: directory) }

        let unverified = try await LocalTokenizerLoader().load(from: directory)
        let captured = try VerifiedModelArtifacts.capture(from: directory)
        let verified = try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true)
            .load(from: directory)

        let unverifiedText = try render(unverified)
        let verifiedText = try render(verified)
        #expect(unverifiedText == "C:hi")
        #expect(verifiedText == unverifiedText)
    }

    @Test("named chat_template list in chat_template.json selects default and tool_use templates")
    func namedListInJSONSidecar() async throws {
        let directory = try makeFixtureDirectory(
            inlineTemplate: Self.templateB,
            jsonSidecar: [
                "chat_template": [
                    ["name": "default", "template": Self.templateA],
                    ["name": "tool_use", "template": Self.templateC],
                ]
            ])
        defer { try? FileManager.default.removeItem(at: directory) }

        let captured = try VerifiedModelArtifacts.capture(from: directory)
        let verified = try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true)
            .load(from: directory)

        #expect(try render(verified) == "A:hi")
        let toolTokens = try verified.applyChatTemplate(
            messages: Self.sampleMessages,
            tools: [["type": "function", "function": ["name": "ping"]]],
            additionalContext: nil)
        #expect(verified.decode(tokenIds: toolTokens, skipSpecialTokens: false) == "C:hi")
    }

    @Test("post-capture chat_template.json disk mutation is ignored by load and rejected by directory check")
    func postCaptureDiskModificationIgnoredAndRejected() async throws {
        let directory = try makeFixtureDirectory(
            inlineTemplate: Self.templateB,
            jsonSidecar: ["chat_template": Self.templateA])
        defer { try? FileManager.default.removeItem(at: directory) }

        let captured = try VerifiedModelArtifacts.capture(from: directory)

        // Tamper with chat_template.json on disk after capture.
        try JSONSerialization.data(withJSONObject: ["chat_template": Self.templateC]).write(
            to: directory.appendingPathComponent("chat_template.json"))

        #expect(throws: VerifiedModelArtifacts.Failure.digestMismatch("chat_template.json")) {
            try captured.verifyMatchesDirectory(directory)
        }

        let verified = try await LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true)
            .load(from: directory)
        #expect(try render(verified) == "A:hi")
    }

    @Test("malformed chat_template.json throws explicit unreadableArtifact error")
    func malformedJSONSidecarThrowsExplicitParseError() async throws {
        let corruptJSONDir = try makeFixtureDirectory(rawJSONSidecar: Data("{not valid json".utf8))
        defer { try? FileManager.default.removeItem(at: corruptJSONDir) }
        let corruptArtifacts = try VerifiedModelArtifacts.capture(from: corruptJSONDir)
        await #expect(throws: VerifiedModelArtifacts.Failure.unreadableArtifact("chat_template.json")) {
            _ = try await LocalTokenizerLoader().load(from: corruptArtifacts)
        }

        let wrongTypeDir = try makeFixtureDirectory(jsonSidecar: ["chat_template": 42])
        defer { try? FileManager.default.removeItem(at: wrongTypeDir) }
        let wrongTypeArtifacts = try VerifiedModelArtifacts.capture(from: wrongTypeDir)
        await #expect(throws: VerifiedModelArtifacts.Failure.unreadableArtifact("chat_template.json")) {
            _ = try await LocalTokenizerLoader().load(from: wrongTypeArtifacts)
        }
    }
}
