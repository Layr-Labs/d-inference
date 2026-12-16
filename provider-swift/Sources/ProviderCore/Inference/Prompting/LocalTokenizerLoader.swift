/// LocalTokenizerLoader -- bridges `swift-transformers`'s `AutoTokenizer`
/// to `mlx-swift-lm`'s `MLXLMCommon.Tokenizer` protocol.
///
/// This mirrors the bridge that mlx-swift-lm's `#adaptHuggingFaceTokenizer`
/// macro expands to, but done by hand because we load tokenizers from a
/// local on-disk cache rather than the Hugging Face Hub. Keeping the
/// bridge in pure Swift lets us avoid pulling in MLXHuggingFace
/// (and its BoringSSL/NIO/Jinja transitive closure) just for the steps of
/// `AutoTokenizer.from(modelFolder:)`, which `load(from:)` runs itself.
///
/// Used by ProviderLoop and the engine/model factories.

import Foundation
import Hub
import MLXLMCommon
import ProviderCoreFoundation
import Tokenizers

public struct LocalTokenizerLoader: TokenizerLoader, Sendable {
    /// The environment the prompt token cache reads its settings from
    /// (`PromptTokenCachePolicy`).
    private let environment: [String: String]

    private let verifiedArtifacts: VerifiedModelArtifacts?
    private let requireVerifiedArtifacts: Bool

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        verifiedArtifacts: VerifiedModelArtifacts? = nil,
        requireVerifiedArtifacts: Bool = false
    ) {
        self.environment = environment
        self.verifiedArtifacts = verifiedArtifacts
        self.requireVerifiedArtifacts = requireVerifiedArtifacts
    }

    public func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        if let verifiedArtifacts {
            return try loadVerified(verifiedArtifacts, diffusionDirectory: directory)
        }
        guard !requireVerifiedArtifacts else { throw VerifiedModelArtifacts.Failure.unverifiedDiskLoadForbidden }
        let modelType = ModelScanner.parseConfigJSON(
            at: directory.appendingPathComponent("config.json")).modelType
        try Qwen4CompatTokenizer.requireFiles(in: directory, modelType: modelType)
        let templateURL = directory.appendingPathComponent("chat_template.jinja")
        let template = FileManager.default.fileExists(atPath: templateURL.path)
            ? try String(contentsOf: templateURL, encoding: .utf8) : nil
        let configFiles = try Self.configFiles(
            configJSON: Self.optionalFile("config.json", in: directory), directory: directory)
        if let inputs = try DiffusionGemmaTokenizerConfiguration.load(from: directory) {
            return try bridgeDiffusion(config: .init(inputs.configurationDictionary()),
                                       data: .init(inputs.dataDictionary()), template: template, modelType: modelType,
                                       configFiles: configFiles)
        }
        let hub = LanguageModelConfigurationFromHub(modelFolder: directory)
        guard let config = try await hub.tokenizerConfig else { throw Tokenizers.TokenizerError.missingConfig }
        return try bridge(config: config, data: await hub.tokenizerData, template: template, modelType: modelType,
                          configFiles: configFiles)
    }

    public func load(from verified: VerifiedModelArtifacts) async throws -> any MLXLMCommon.Tokenizer {
        try loadVerified(verified, diffusionDirectory: nil)
    }

    private func loadVerified(
        _ verified: VerifiedModelArtifacts, diffusionDirectory: URL?
    ) throws -> any MLXLMCommon.Tokenizer {
        try verified.verifyDigests()
        let modelType = try verified.parseConfigJSON().modelType
        try Qwen4CompatTokenizer.requireFiles(in: verified, modelType: modelType)
        let jinjaTemplate = try verified.bytes(for: "chat_template.jinja").flatMap {
            try TemplateRenderCheck.parseChatTemplateJinja(data: $0, artifactName: "chat_template.jinja")
        }
        let jsonTemplate = try verified.bytes(for: "chat_template.json").flatMap {
            try TemplateRenderCheck.parseChatTemplateJSON(data: $0, artifactName: "chat_template.json")
        }
        let configFiles = try Self.configFiles(
            configJSON: verified.requiredBytes(for: "config.json"), directory: diffusionDirectory)
        if modelType == "diffusion_gemma" {
            guard let diffusionDirectory else { throw VerifiedModelArtifacts.Failure.unverifiedDiskLoadForbidden }
            try verified.verifyMatchesDirectory(diffusionDirectory)
            let inputs = try DiffusionGemmaTokenizerConfiguration.load(from: diffusionDirectory)
            try verified.verifyMatchesDirectory(diffusionDirectory)
            guard let inputs else { throw Tokenizers.TokenizerError.missingConfig }
            return try bridgeDiffusion(
                config: .init(inputs.configurationDictionary()),
                data: .init(inputs.dataDictionary()),
                template: jinjaTemplate ?? jsonTemplate?.primaryTemplateString,
                modelType: modelType, configFiles: configFiles)
        }
        func fields(_ name: String) throws -> [NSString: Any] {
            guard let parsed = try JSONSerialization.jsonObject(with: verified.requiredBytes(for: name))
                    as? [NSString: Any] else { throw VerifiedModelArtifacts.Failure.unreadableArtifact(name) }
            return parsed
        }
        var tokenizerConfigFields = try fields("tokenizer_config.json")
        if let jsonTemplate {
            tokenizerConfigFields["chat_template"] = jsonTemplate.rawJSONObject
        }
        return try bridge(
            config: Config(tokenizerConfigFields),
            data: Config(try fields("tokenizer.json")),
            template: jinjaTemplate,
            modelType: modelType,
            configFiles: configFiles)
    }

    /// The config files whose token ids bound the model's tables beside the
    /// tokenizer's: `config.json` as given, and `generation_config.json` from
    /// `directory`, where the provider reads it.
    private static func configFiles(configJSON: Data?, directory: URL?) throws -> [(name: String, data: Data)] {
        let generation = try directory.flatMap { try optionalFile("generation_config.json", in: $0) }
        return [("config.json", configJSON), ("generation_config.json", generation)]
            .compactMap { name, data in data.map { (name, $0) } }
    }

    private static func optionalFile(_ name: String, in directory: URL) throws -> Data? {
        let url = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }

    private func bridgeDiffusion(
        config: Config, data: Config, template: String?, modelType: String?,
        configFiles: [(name: String, data: Data)]
    ) throws -> LocalTokenizerBridge {
        let ids = try TokenIDs(config: config, data: data, configFiles: configFiles)
        return try LocalTokenizerBridge(PreTrainedTokenizer(tokenizerConfig: config, tokenizerData: data),
                                        chatTemplate: template, modelType: modelType, tokenIDs: ids,
                                        promptCacheConfigurations: nil, environment: environment)
    }

    private func bridge(
        config: Config, data: Config, template: String?, modelType: String?,
        configFiles: [(name: String, data: Data)]
    ) throws -> LocalTokenizerBridge {
        let config = Qwen4CompatTokenizer.resolvingTokenizerClass(Self.resolvingDecodeCleanup(config), modelType: modelType)
        let ids = try TokenIDs(config: config, data: data, configFiles: configFiles)
        let upstream = try PreTrainedTokenizer(tokenizerConfig: config, tokenizerData: data)
        let segments = Qwen4NativeChatEncoding.applies(modelType: modelType)
            ? try Qwen4NativeChatEncoding.segmentTokenizer(structure: upstream, tokenizerConfig: config, tokenizerData: data)
            : nil
        let configurations: PromptTokenCache.Configurations? =
            segments == nil && PromptTokenCachePolicy.isEnabled(environment: environment)
            ? .init(tokenizerConfig: config, tokenizerData: data) : nil
        return LocalTokenizerBridge(upstream, chatTemplate: template, modelType: modelType, tokenIDs: ids,
                                    promptCacheConfigurations: configurations, environment: environment,
                                    qwen4Segments: segments)
    }

    /// swift-transformers reads an absent `clean_up_tokenization_spaces` as true; Python
    /// Transformers reads it as false. Cleanup rewrites decoded text: `git add .` comes back
    /// as `git add.`, and a streamed `'start'` as `''start'`. Gemma 4's published config omits
    /// the key. This resolves it in memory, so the verified files stay as they are; cleanup
    /// runs only on decode, so input IDs do not change. An explicit Boolean is kept.
    private static func resolvingDecodeCleanup(_ config: Config) -> Config {
        let key: BinaryDistinctString = "clean_up_tokenization_spaces"
        guard var fields = config.dictionary(), fields[key]?.boolean() == nil else { return config }
        fields[key] = Config(false)
        return Config(fields)
    }
}

/// The ids a tokenizer's files and its model's config files assign, read from the
/// same parsed `Config` objects the tokenizer is built from.
private struct TokenIDs {
    let assigned: Result<ClosedRange<Int>?, EngineV2TokenIDBounds.Refusal>
    /// The ids a unigram tokenizer can decode; nil when it looks ids up.
    let unigramPieces: Range<Int>?

    /// Build before the tokenizer: construction indexes a unigram's unknown piece unchecked.
    init(config: Config, data: Config, configFiles: [(name: String, data: Data)]) throws {
        unigramPieces = try EngineV2TokenIDBounds.unigramPieceIDs(tokenizerData: data)
        assigned = EngineV2TokenIDBounds.assignedTokenIDs(
            tokenizerConfig: config, tokenizerData: data, configFiles: configFiles)
    }
}

/// Adapter that satisfies `MLXLMCommon.Tokenizer` by forwarding to the
/// `swift-transformers` Tokenizer. The underlying type is a class instance
/// from a third-party library that doesn't conform to `Sendable`; we wrap
/// it as `@unchecked Sendable` because every concrete tokenizer in the
/// library is internally thread-safe (read-only after construction).
private struct LocalTokenizerBridge: @unchecked Sendable, MLXLMCommon.Tokenizer, PromptTokenCaching,
    EngineV2AssignedTokenIDs
{
    private let upstream: any Tokenizers.Tokenizer
    private let tokenIDs: TokenIDs
    private let chatTemplate: String?
    private let modelType: String?
    /// Nemotron's filters, which every render uses.
    private let nemotronFilters: [String: any Sendable]?
    /// The renamed `string` filter of a family a request may render with
    /// Transformers' filters (`HFTemplateFilters`); the request's own wins.
    private let transformersBinding: [String: any Sendable]?
    let promptTokenCache: PromptTokenCache?
    /// Byte values by token ID, when the decoder holds `<0xHH>` tokens back.
    private let heldBackBytes: [Int: UInt8]
    /// Qwen4-35B-A3B's native encoder's tokenizers (`Qwen4NativeChatEncoding`),
    /// when it renders this model's prompts instead of the template.
    private let qwen4Segments: Qwen4DualSegmentTokenizer?
    /// Its long segments' IDs within a prompt-cache scope (`Qwen4SegmentTokenCache`).
    private let qwen4SegmentCache: Qwen4SegmentTokenCache?

    init(
        _ upstream: any Tokenizers.Tokenizer, chatTemplate: String?, modelType: String?, tokenIDs: TokenIDs,
        promptCacheConfigurations: PromptTokenCache.Configurations?, environment: [String: String],
        qwen4Segments: Qwen4DualSegmentTokenizer? = nil
    ) {
        self.upstream = upstream
        self.tokenIDs = tokenIDs
        self.qwen4Segments = qwen4Segments
        self.qwen4SegmentCache = qwen4Segments != nil && Qwen4SegmentTokenCache.enabledInProcess
            ? Qwen4SegmentTokenCache() : nil
        heldBackBytes = Self.byteTokens(heldBackBy: upstream)
        self.chatTemplate = chatTemplate.map {
            HFTemplateFilters.bindingFilters(
                in: NemotronTemplateFilters.bindingFilters(
                    in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls($0)), modelType: modelType),
                modelType: modelType, environment: environment)
        }
        self.modelType = modelType
        nemotronFilters = NemotronTemplateFilters.additionalContext(modelType: modelType)
        transformersBinding = HFTemplateFilters.bindingContext(modelType: modelType, environment: environment)
        if let promptCacheConfigurations, let template = self.chatTemplate,
            let pretrained = upstream as? PreTrainedTokenizer
        {
            promptTokenCache = PromptTokenCache(
                upstream: pretrained, configurations: promptCacheConfigurations,
                chatTemplate: template,
                selfCheckContext: nemotronFilters ?? transformersBinding,
                environment: environment)
        } else {
            promptTokenCache = nil
        }
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    var assignedTokenIDs: Result<ClosedRange<Int>?, EngineV2TokenIDBounds.Refusal>? { tokenIDs.assigned }

    /// A unigram tokenizer indexes its pieces without a check, and the logits can be
    /// wider than its vocabulary: an id it does not hold decodes to nothing.
    private func decodable(_ tokenIds: [Int]) -> [Int] {
        tokenIDs.unigramPieces.map { pieces in tokenIds.filter(pieces.contains) } ?? tokenIds
    }

    /// swift-transformers' `ByteFallbackDecoder` releases `<0xHH>` tokens only when a later
    /// token arrives, so a decode ending in them drops them and shows nothing pending: Gemma 4
    /// lost a reply's last character outside its vocabulary, and `DetokenizerV2` could restart
    /// its segment inside one. A partial run reads as U+FFFD, which `DetokenizerV2` holds back.
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        let tokenIds = decodable(tokenIds)
        let text = upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
        guard !heldBackBytes.isEmpty else { return text }
        var bytes: [UInt8] = []
        // With `skipSpecialTokens` upstream drops special tokens before its decoder runs, so one
        // inside or after the run does not end it.
        for id in tokenIds.reversed() {
            if let byte = heldBackBytes[id] {
                bytes.append(byte)
            } else if !skipSpecialTokens || !upstream.decode(tokens: [id], skipSpecialTokens: true).isEmpty {
                break
            }
        }
        return bytes.isEmpty ? text : text + String(decoding: bytes.reversed(), as: UTF8.self)
    }

    /// The `<0xHH>` tokens of a decoder that holds them back: a lone one decodes to nothing.
    /// Empty for a decoder that spells or releases them, so a fixed upstream turns this off.
    private static func byteTokens(heldBackBy upstream: any Tokenizers.Tokenizer) -> [Int: UInt8] {
        var bytes: [Int: UInt8] = [:]
        for value in UInt8.min...UInt8.max {
            let token = String(format: "<0x%02X>", value)
            // A token outside the vocabulary converts to the unknown ID.
            if let id = upstream.convertTokenToId(token), upstream.convertIdToToken(id) == token {
                bytes[id] = value
            }
        }
        guard let probe = bytes.keys.first,
            upstream.decode(tokens: [probe], skipSpecialTokens: false).isEmpty
        else { return [:] }
        return bytes
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        decodable([id]).isEmpty ? nil : upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try TemplateRenderStack.run {
            try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
        }
    }

    /// The template's tokens, rendered on the calling thread: every caller is already on the render stack
    /// (`TemplateRenderStack`), which a template that recurses over a nested tool schema needs.
    private func renderedTokens(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        if let qwen4Segments {
            // The template context's controls, without the template's filter bindings.
            return try Qwen4NativeChatEncoding.tokens(
                messages: messages, tools: tools, additionalContext: additionalContext, tokenizer: qwen4Segments)
        }
        let effectiveContext = effectiveContext(additionalContext)
        do {
            if let chatTemplate {
                return try upstream.applyChatTemplate(
                    messages: messages,
                    chatTemplate: .literal(chatTemplate),
                    addGenerationPrompt: true,
                    truncation: false,
                    maxLength: nil,
                    tools: tools,
                    additionalContext: effectiveContext
                )
            }
            return try upstream.applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: effectiveContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }

    /// Same tokens as the unscoped call; pieces seen before in this cache scope
    /// are reused (`PromptTokenCache`).
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        promptCacheScope: String
    ) throws -> [Int] {
        try TemplateRenderStack.run {
            if let qwen4Segments, let qwen4SegmentCache {
                // The native encoder, reusing this scope's earlier long segments.
                return try Qwen4NativeChatEncoding.tokens(
                    messages: messages, tools: tools, additionalContext: additionalContext,
                    tokenizer: qwen4SegmentCache.scoped(qwen4Segments, scope: promptCacheScope))
            }
            if let promptTokenCache, let tokens = promptTokenCache.applyChatTemplate(
                messages: messages, tools: tools,
                additionalContext: effectiveContext(additionalContext), scope: promptCacheScope)
            {
                return tokens
            }
            return try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
        }
    }

    private func effectiveContext(_ additionalContext: [String: any Sendable]?) -> [String: any Sendable]? {
        var effectiveContext = additionalContext ?? [:]
        if let filters = nemotronFilters {
            effectiveContext.merge(filters) { _, referenceFilter in referenceFilter }
        }
        if let binding = transformersBinding {
            effectiveContext.merge(binding) { requested, _ in requested }
        }
        return effectiveContext.isEmpty ? nil : effectiveContext
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]], chatTemplate: String
    ) throws -> [Int] {
        try applyChatTemplate(messages: messages, chatTemplate: chatTemplate,
                              tools: nil, additionalContext: nil)
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]], chatTemplate: String,
        tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try TemplateRenderStack.run {
                try upstream.applyChatTemplate(
                    messages: messages,
                    chatTemplate: .literal(normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(chatTemplate))),
                    addGenerationPrompt: true, truncation: false, maxLength: nil,
                    tools: tools, additionalContext: additionalContext)
            }
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
