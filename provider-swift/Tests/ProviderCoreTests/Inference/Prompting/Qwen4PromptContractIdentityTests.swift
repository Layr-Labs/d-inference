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
        ("fixture", "03ec8404f8ae218faa5b26668a8b44fcd22b48c0dfbcf4c5f9ed76dbb7003b3f"),
        ("qwen4_exp", "48b82e7bf0e09cee915f16b48dff8f995ffde9dd513427e3f71f60714d9d8544"),
        ("qwen3_5_moe", "aa399710096f02187cb35c3ad451fc4d14cdd592254bfa0979034b47b2665fb8"),
        ("gemma4", "4fe19d708b60d03cbe33d3d1ec1d4b20ec1f5b01751a396874394034da6f66c9"),
        ("nemotron_h", "d5f709b77b5a8836344bd6c3a5278183eca1bd2bf8c3ea35b9aa80a44f8d9884"),
        ("inkling2", "14119e11e4a1af043a2624c3102cb8186030181cef8e1679cc8fedb97e4402e9"),
        ("mimo_v2", "5bb48fba2406c13b4a203a8eebfe9d83ea481278a6a7a7c04ca56447727717b0"),
        ("glm5_next", "37831142304dfabaf077a6ada8669bf9721f3bac34cada07c149d25b701a4697"),
        ("gpt_oss", "b3e303843dcd7b865afc9335b433c08d923c58d28746dc91d521849b5ce51550"),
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
            ("qwen4_moe", "efc04a39a19b4f4efcdd57e1f658ba0e8bb474a6d53dcdfa8dff79ac2b0c19ef",
             "c40d7654643af70b0d756ee6c1ad0ec94e0667ee13c0a0c8fd032e1e9747db01",
             "24233482c2261530223f765aec2b05ee6329144fbcbeccdadc1df48f1e145692"),
            ("qwen4_moe_text", "ed782dd11874276d20601d55547be9a8f8aa13f10ad62b88d62cecb0646adf3c",
             "fb1dc5aa27a2bd576cf49432805280ef4b03921c1343d1870522eb1a13dbd622",
             "ce6848bfae7bd4e2214a1bcc9bd47bee94edd99fafedc729b4781416a938b172"),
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
