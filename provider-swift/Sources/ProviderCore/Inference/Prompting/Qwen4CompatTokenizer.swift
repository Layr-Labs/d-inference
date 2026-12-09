// Copyright © 2026 Eigen Labs.
import Foundation
import Hub
import ProviderCoreFoundation

/// Qwen4-35B-A3B (`qwen4_moe`) publishes its tokenizer and chat encoder as
/// remote Python code (`tiktoken.model`, `tokenization_qwen4.py`,
/// `encoding_qwen4.py`); its `tokenizer_config.json` names the class
/// `Qwen4Tokenizer`, which swift-transformers does not know. Qwen ships a
/// conventional `tokenizer.json` and `chat_template.jinja` beside them
/// (`tokenizer-compat/`), with the same vocabulary and added-token IDs; the
/// served artifact carries those two files at its root, and the provider
/// serves from them.
///
/// A snapshot without them cannot render or tokenize a prompt the way the
/// model was trained, so it fails closed: discovery skips it with a warning
/// (`ModelScanner.parseModelInfo`), and a load refuses it with
/// `Failure.missingCompatFiles` before the tokenizer is built. With them, the
/// remote-code class name is read as the byte-level BPE tokenizer
/// `tokenizer.json` describes, in memory only: the verified files stay as
/// published.
enum Qwen4CompatTokenizer {
    static let modelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    /// The files the provider renders and tokenizes with, at the snapshot root.
    static let requiredFiles = ["tokenizer.json", "chat_template.jinja"]
    static let remoteCodeTokenizerClass = "Qwen4Tokenizer"
    /// swift-transformers' name for the byte-level BPE model `tokenizer.json` holds.
    static let servingTokenizerClass = "Qwen2Tokenizer"

    enum Failure: Error, Equatable, LocalizedError {
        case missingCompatFiles([String])

        var errorDescription: String? {
            switch self {
            case .missingCompatFiles(let files):
                "This Qwen4 MoE snapshot lacks \(files.joined(separator: " and ")): its own tokenizer is remote "
                    + "Python code. Serve the artifact that carries Qwen's tokenizer-compat tokenizer.json and "
                    + "chat_template.jinja at its root."
            }
        }
    }

    static func applies(modelType: String?) -> Bool {
        modelType.map(modelTypes.contains) == true
    }

    /// The required files `directory` lacks (as regular files, following HF
    /// snapshot symlinks); empty for every other model type.
    static func missingFiles(in directory: URL, modelType: String?) -> [String] {
        guard applies(modelType: modelType) else { return [] }
        return requiredFiles.filter { name in
            let url = directory.appendingPathComponent(name).resolvingSymlinksInPath()
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                (attributes[.size] as? NSNumber)?.int64Value ?? 0 > 0
            else { return true }
            return false
        }
    }

    /// Throws `Failure.missingCompatFiles` when a `qwen4_moe` snapshot lacks
    /// a required file.
    static func requireFiles(in directory: URL, modelType: String?) throws {
        let missing = missingFiles(in: directory, modelType: modelType)
        guard missing.isEmpty else { throw Failure.missingCompatFiles(missing) }
    }

    static func requireFiles(in artifacts: VerifiedModelArtifacts, modelType: String?) throws {
        guard applies(modelType: modelType) else { return }
        let missing = try requiredFiles.filter { try artifacts.bytes(for: $0)?.isEmpty != false }
        guard missing.isEmpty else { throw Failure.missingCompatFiles(missing) }
    }

    /// `tokenizer_config.json` as swift-transformers reads it: a `qwen4_moe`
    /// snapshot's remote-code class name becomes the BPE class its
    /// `tokenizer.json` is. Every other configuration is returned unchanged.
    static func resolvingTokenizerClass(_ config: Config, modelType: String?) -> Config {
        let key: BinaryDistinctString = "tokenizer_class"
        guard applies(modelType: modelType), var fields = config.dictionary(),
            fields[key]?.string() == remoteCodeTokenizerClass
        else { return config }
        fields[key] = Config(servingTokenizerClass)
        return Config(fields)
    }
}
