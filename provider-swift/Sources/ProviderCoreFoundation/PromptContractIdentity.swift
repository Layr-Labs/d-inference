import Crypto
import Foundation

public enum PromptContractIdentity {
    public static let normalizationVersion = "darkbloom-request-normalization-v9"
    public static let rendererVersion = "swift-jinja-request-date-compatible-v4"
    public static let tokenizerVersion = "huggingface-tokenizer-json-v1"
    public static let blockHashVersion = "darkbloom-block-chain-v1"
    public static let blockSize: UInt32 = 256

    /// Qwen4-35B-A3B's types. Its prompts are not swift-jinja renders of its
    /// template: the native encoder (`encoding_qwen4.py`'s port) prints tool
    /// JSON as Transformers does and tokenizes each segment on its own, and
    /// with the encoder off the template renders with Transformers' filters.
    /// No coordinator prompt sidecar renders either, so a plan made from the
    /// shared renderer would contradict every receipt
    /// (`prompt_anchor_mismatch`). Its contract names its own renderer, which
    /// no sidecar or verified artifact matches: nothing plans its prompts
    /// until the platform renders them the same way (`renderer(modelType:environment:)`).
    public static let qwen4MoEModelTypes: Set<String> = ["qwen4_moe", "qwen4_moe_text"]
    /// The renderer of a `qwen4_moe` contract with the native encoder on (the default).
    public static let qwen4NativeEncoderRenderer = "qwen4-native-encoder-v1"
    /// The renderer of a `qwen4_moe` contract with `DARKBLOOM_QWEN4_NATIVE_ENCODER=0`.
    public static let qwen4TemplateRenderer = "qwen4-moe-template-transformers-json-v1"
    /// The native encoder's switch (`Qwen4NativeChatEncoding` in ProviderCore).
    public static let qwen4NativeEncoderEnvironmentKey = "DARKBLOOM_QWEN4_NATIVE_ENCODER"

    /// Whether `qwen4_moe` prompts come from the native encoder: unless the
    /// switch is `0`, `false`, `no` or `off`.
    public static func qwen4NativeEncoderEnabled(environment: [String: String]) -> Bool {
        let raw = environment[qwen4NativeEncoderEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// The Gemma 4 model types whose chat template may render natively.
    public static let gemma4NativeEncoderModelTypes: Set<String> = ["gemma4", "gemma4_text"]
    /// The renderer of a `gemma4` / `gemma4_text` contract while the native
    /// encoder serves prompts (`DARKBLOOM_GEMMA4_NATIVE_ENCODER=on`) and the
    /// model's standalone `chat_template.jinja` is a supported served artifact.
    /// Shadow, off, an unsupported template or a missing template keep
    /// `rendererVersion`.
    public static let gemma4NativeEncoderRenderer = "gemma4-native-encoder-v1"
    /// The qat served Gemma 4 chat template's raw SHA-256 (also pinned by
    /// `Gemma4ToolConstraintContract` in ProviderCore).
    public static let gemma4NativeEncoderTemplateSHA256 =
        "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
    /// Every served Gemma 4 chat template raw SHA-256 the native encoder ports:
    /// the qat template and the non-qat (26B / 8-bit) template.
    public static let gemma4NativeEncoderTemplateSHA256s: Set<String> = [
        gemma4NativeEncoderTemplateSHA256,
        "85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98",
    ]
    /// The Gemma 4 native chat encoder's switch (`Gemma4NativeChatEncoding` in
    /// ProviderCore): `off` (default), `shadow` (serve swift-jinja, compare
    /// native off-path) or `on` (serve native with fallback and shadow checks).
    public static let gemma4NativeEncoderEnvironmentKey = "DARKBLOOM_GEMMA4_NATIVE_ENCODER"

    public enum Gemma4NativeEncoderMode: String, Sendable, Equatable {
        case off
        case shadow
        case on
    }

    /// `off` unless the trimmed, case-insensitive value is `shadow` or one of
    /// `on`, `1`, `true`, `yes`. Unknown values stay off.
    public static func gemma4NativeEncoderMode(
        environment: [String: String]
    ) -> Gemma4NativeEncoderMode {
        let raw = environment[gemma4NativeEncoderEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch raw {
        case "shadow": return .shadow
        case "on", "1", "true", "yes": return .on
        default: return .off
        }
    }

    /// Whether `gemma4` / `gemma4_text` prompts are served by the native
    /// encoder (`on`; `shadow` and `off` serve swift-jinja).
    public static func gemma4NativeChatEncoderEnabled(environment: [String: String]) -> Bool {
        gemma4NativeEncoderMode(environment: environment) == .on
    }

    /// The renderer component of the contract of a model of `modelType`:
    /// `rendererVersion` for every family but Qwen4-35B-A3B's
    /// (`qwen4MoEModelTypes`), which gets its own.
    public static func renderer(
        modelType: String?, templateSHA256: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return rendererVersion
        }
        if qwen4MoEModelTypes.contains(type) {
            return qwen4NativeEncoderEnabled(environment: environment)
                ? qwen4NativeEncoderRenderer : qwen4TemplateRenderer
        }
        if gemma4NativeEncoderModelTypes.contains(type),
            gemma4NativeEncoderMode(environment: environment) == .on,
            let templateSHA256 = templateSHA256?.lowercased(),
            gemma4NativeEncoderTemplateSHA256s.contains(templateSHA256)
        {
            return gemma4NativeEncoderRenderer
        }
        return rendererVersion
    }

    public enum Error: Swift.Error, Equatable {
        case invalidArtifact
    }

    /// `renderer`: `rendererVersion` unless the model renders its own way
    /// (`renderer(modelType:environment:)`).
    public static func compute(files: [ManifestFile], renderer: String = rendererVersion) throws -> String {
        let artifacts = files.filter {
            $0.role == "tokenizer" || $0.role == "template" || $0.role == "config"
        }.sorted {
            if $0.role != $1.role { return $0.role < $1.role }
            if $0.path != $1.path { return $0.path < $1.path }
            return $0.sha256 < $1.sha256
        }
        guard !artifacts.isEmpty, artifacts.count <= Int(UInt32.max) else {
            throw Error.invalidArtifact
        }

        var encoded = Data()
        try appendField(Data("darkbloom.prompt-contract.v1".utf8), to: &encoded)
        appendUInt32(UInt32(artifacts.count), to: &encoded)
        for artifact in artifacts {
            guard validRelativePath(artifact.path),
                  artifact.sha256 == artifact.sha256.lowercased(),
                  let digest = Data(hex: artifact.sha256),
                  digest.count == 32
            else {
                throw Error.invalidArtifact
            }
            try appendField(Data(artifact.role.utf8), to: &encoded)
            try appendField(Data(artifact.path.utf8), to: &encoded)
            try appendField(digest, to: &encoded)
        }
        for (name, value) in [
            ("normalization", normalizationVersion),
            ("renderer", renderer),
            ("tokenizer", tokenizerVersion),
            ("block_hash", blockHashVersion),
        ] {
            try appendField(Data(name.utf8), to: &encoded)
            try appendField(Data(value.utf8), to: &encoded)
        }
        try appendField(Data("block_size".utf8), to: &encoded)
        appendUInt32(blockSize, to: &encoded)
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    /// The contract of the model in `modelDirectory`, its renderer chosen by
    /// its `config.json` `model_type` (`renderer(modelType:environment:)`).
    public static func compute(
        modelDirectory: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let root = modelDirectory.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let standaloneTemplate = root.appendingPathComponent("chat_template.jinja")
        guard let templateData = try? Data(contentsOf: standaloneTemplate),
              let template = String(data: templateData, encoding: .utf8),
              PromptRenderDate.supportsTemplate(template),
              TemplateRenderCheck.templateSources(at: root).allSatisfy(PromptRenderDate.supportsTemplate),
              TemplateRenderCheck.renderOK(at: root) == true
        else {
            throw Error.invalidArtifact
        }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw Error.invalidArtifact
        }
        var files: [ManifestFile] = []
        var modelType: String?
        for case let entry as URL in enumerator {
            let name = entry.lastPathComponent
            guard ModelScanner.integrityFileNames.contains(name) else { continue }
            let role = ModelScanner.roleFor(filename: name)
            guard role == "tokenizer" || role == "template" || role == "config" else {
                continue
            }
            let entryPath = entry.standardizedFileURL.path
            guard entryPath.hasPrefix(rootPrefix) else { throw Error.invalidArtifact }
            let relativePath = String(entryPath.dropFirst(rootPrefix.count))
            let data = try Data(contentsOf: entry, options: [.mappedIfSafe])
            if relativePath == "config.json" {
                modelType = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["model_type"] as? String
            }
            files.append(ManifestFile(
                path: relativePath,
                sizeBytes: Int64(data.count),
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                role: role
            ))
        }
        let paths = Set(files.map(\.path))
        guard paths.contains("config.json"),
              paths.contains("tokenizer.json"),
              paths.contains("tokenizer_config.json")
                || paths.contains("chat_template.jinja")
                || paths.contains("chat_template.json")
        else {
            throw Error.invalidArtifact
        }
        let templateSHA256 = SHA256.hash(data: templateData)
            .map { String(format: "%02x", $0) }.joined()
        return try compute(
            files: files,
            renderer: renderer(
                modelType: modelType, templateSHA256: templateSHA256, environment: environment))
    }

    private static func validRelativePath(_ path: String) -> Bool {
        !path.isEmpty
            && !path.hasPrefix("/")
            && !path.contains("\\")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    private static func appendField(_ value: Data, to output: inout Data) throws {
        guard value.count <= Int(UInt32.max) else { throw Error.invalidArtifact }
        appendUInt32(UInt32(value.count), to: &output)
        output.append(value)
    }

    private static func appendUInt32(_ value: UInt32, to output: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { output.append(contentsOf: $0) }
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
