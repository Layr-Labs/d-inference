// Copyright © 2026 Eigen Labs.
import Crypto
import Foundation
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B's prompt contract names its own renderer (F22): no
/// coordinator prompt sidecar renders its prompts (native encoder, or its
/// template with Transformers' filters), so nothing may share its contract or
/// plan it. Every other family keeps its contract byte for byte.
@Suite("Qwen4 prompt contract identity")
struct Qwen4PromptContractIdentityTests {
    /// A model directory holding the contract's three files for `modelType`.
    static func directory(modelType: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "prompt-contract-\(modelType)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data(#"{"model_type":"\#(modelType)"}"#.utf8).write(to: root.appendingPathComponent("config.json"))
        try Data(#"{"version":"1.0"}"#.utf8).write(to: root.appendingPathComponent("tokenizer.json"))
        try Data("{{ messages }}".utf8).write(to: root.appendingPathComponent("chat_template.jinja"))
        return root
    }

    /// The directory's files as a manifest, as the coordinator hashes them.
    static func manifest(_ root: URL) throws -> [ManifestFile] {
        try [("config.json", "config"), ("tokenizer.json", "tokenizer"), ("chat_template.jinja", "template")]
            .map { name, role in
                let data = try Data(contentsOf: root.appendingPathComponent(name))
                return ManifestFile(path: name, sizeBytes: Int64(data.count),
                                    sha256: SHA256Hex.digest(data), role: role)
            }
    }

    /// Contracts computed before F22 for these directories: unchanged.
    static let unchanged: [(String, String)] = [
        ("fixture", "068f2f372d88be7b65cd5c8bc0362256dbe430d95196a7e574e686c6e4f77710"),
        ("qwen4_exp", "e7662e202f304448667feecbd2d24a4d9a51b99a08b8f6f5149de2c0496ca513"),
        ("qwen3_5_moe", "d8c20a537d34d49ead53e6321304404f25cbef4dc123280002406f2773609c23"),
        ("gemma4", "3e8ca0cc9324206de8b7e9ab5e410c0999fbf9406641135864ac22b925f4bb9c"),
        ("nemotron_h", "21af70966306eed87b86de3e48c7294f248956bbf23bae3df8f974d8047188bd"),
        ("inkling2", "67729a8415e8d297b613b44603eb08ea95dbda1082021d5f3a25b9c64351b093"),
        ("mimo_v2", "6c38df80f5d36f25dec9c4e1926d50de07906a4fd41a3cf73d40fe59a9422802"),
        ("glm5_next", "f02138ebdae2741aec7ceb2b4b85e770873f45d64ae276e16e26b793dc83b611"),
        ("gpt_oss", "8a1078f2f4121c8e12c4bcab6ae9a81a8f232b39560ea93c6f461de575a3c7fa"),
    ]

    @Test func everyOtherFamilyKeepsItsContract() throws {
        #expect(PromptContractIdentity.rendererVersion == "swift-jinja-request-date-compatible-v4")
        for (type, id) in Self.unchanged {
            let root = try Self.directory(modelType: type)
            defer { try? FileManager.default.removeItem(at: root) }
            for environment in [[:], [PromptContractIdentity.qwen4NativeEncoderEnvironmentKey: "0"]] {
                #expect(try PromptContractIdentity.compute(modelDirectory: root, environment: environment) == id, "\(type)")
            }
            #expect(try PromptContractIdentity.compute(files: Self.manifest(root)) == id, "\(type)")
            #expect(PromptContractIdentity.renderer(modelType: type, environment: [:])
                == PromptContractIdentity.rendererVersion)
        }
    }

    /// The native encoder's contract by default, the template route's with
    /// the encoder off; neither is the shared renderer's, which a sidecar
    /// holding these files would compute.
    @Test func qwen4MoEHasItsOwnContract() throws {
        let key = PromptContractIdentity.qwen4NativeEncoderEnvironmentKey
        #expect(key == Qwen4NativeChatEncoding.environmentKey)
        let cases: [(String, native: String, template: String, shared: String)] = [
            ("qwen4_moe", "da45f99b4bcfa9f63d1f0c7edecf38f39882ec22de9f78e6970b70f5f182f5a8",
             "e7729d3a8acb2e1f573ffdc2b13e0d6baf7c56f5d0c8168eeb01d005291221b3",
             "3584ec64f33d8428dbbe2342024f13f6073c30e5cb9ea0670c4ef992267135eb"),
            ("qwen4_moe_text", "5af3aa4df8731196fbe7ff20d3f4a952ce49704d0b2e5e606a4a17b591658126",
             "1ea8b9f2bc6bcb9a33317113669b3a9bb261cc3604c13d17c33a783c6f78c205",
             "48d7daeb999bcdd3324e3153512d77055861971f6fb09f9515522e31bb5e4edf"),
        ]
        for (type, native, template, shared) in cases {
            let root = try Self.directory(modelType: type)
            defer { try? FileManager.default.removeItem(at: root) }
            #expect(try PromptContractIdentity.compute(modelDirectory: root, environment: [:]) == native, "\(type)")
            #expect(try PromptContractIdentity.compute(modelDirectory: root, environment: [key: " 1 "]) == native)
            for off in ["0", "false", "NO", " off "] {
                #expect(try PromptContractIdentity.compute(modelDirectory: root, environment: [key: off]) == template,
                        "\(type) \(off)")
            }
            let files = try Self.manifest(root)
            #expect(try PromptContractIdentity.compute(files: files) == shared)
            #expect(try PromptContractIdentity.compute(
                files: files, renderer: PromptContractIdentity.qwen4NativeEncoderRenderer) == native)
            #expect(try PromptContractIdentity.compute(
                files: files, renderer: PromptContractIdentity.qwen4TemplateRenderer) == template)
        }
        // The switch reads the same way on both sides.
        for value in [nil, "", "1", "on", "0", "false", "no", "off", " OFF "] {
            let environment = value.map { [key: $0] } ?? [:]
            #expect(Qwen4NativeChatEncoding.enabled(environment: environment)
                == PromptContractIdentity.qwen4NativeEncoderEnabled(environment: environment))
        }
    }
}

private enum SHA256Hex {
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
