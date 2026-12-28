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
    private let gemma4OracleHooks: Gemma4NativeOracleHooks?

    private let verifiedArtifacts: VerifiedModelArtifacts?
    private let requireVerifiedArtifacts: Bool
    /// Builds the tokenizer's byte vocabulary in the background as soon as the
    /// tokenizer is loaded, for the engine that a serving load builds next.
    var preparesByteVocabulary = false

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        verifiedArtifacts: VerifiedModelArtifacts? = nil,
        requireVerifiedArtifacts: Bool = false
    ) {
        self.environment = environment
        self.verifiedArtifacts = verifiedArtifacts
        self.requireVerifiedArtifacts = requireVerifiedArtifacts
        self.gemma4OracleHooks = nil
    }

    init(environment: [String: String], gemma4OracleHooks: Gemma4NativeOracleHooks) {
        self.environment = environment
        self.gemma4OracleHooks = gemma4OracleHooks
        self.verifiedArtifacts = nil
        self.requireVerifiedArtifacts = false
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
        // The steps of `AutoTokenizer.from(modelFolder:)`, with decode cleanup
        // resolved and the configurations kept for the prompt token cache.
        let hub = LanguageModelConfigurationFromHub(modelFolder: directory)
        guard let config = try await hub.tokenizerConfig else {
            throw Tokenizers.TokenizerError.missingConfig
        }
        return try bridge(config: config, data: await hub.tokenizerData, template: template, modelType: modelType,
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
        let tokenizerConfig = Qwen4CompatTokenizer.resolvingTokenizerClass(
            Self.resolvingDecodeCleanup(config), modelType: modelType)
        let ids = try TokenIDs(config: tokenizerConfig, data: data, configFiles: configFiles)
        let upstream = try PreTrainedTokenizer(tokenizerConfig: tokenizerConfig, tokenizerData: data)
        let qwen4Segments: Qwen4DualSegmentTokenizer? =
            Qwen4NativeChatEncoding.applies(modelType: modelType)
            ? try Qwen4NativeChatEncoding.segmentTokenizer(
                structure: upstream, tokenizerConfig: tokenizerConfig, tokenizerData: data)
            : nil
        let gemma4BosToken: String? =
            Gemma4NativeChatEncoding.mode(environment: environment) != .off
            && Gemma4NativeChatEncoding.applies(modelType: modelType, enabled: true)
            ? Self.gemma4BosToken(from: tokenizerConfig)
            : nil
        let configurations: PromptTokenCache.Configurations? =
            qwen4Segments == nil && PromptTokenCachePolicy.isEnabled(environment: environment)
            ? .init(tokenizerConfig: tokenizerConfig, tokenizerData: data) : nil
        // The SDK batch fallback also needs the verified mapping when incremental
        // decoding is explicitly disabled. Verification stays lazy in the bridge.
        let needsByteVocabulary = IncrementalDetokenizerPolicy.enabled(environment: environment)
            || Qwen4DetokBatch.enabled(modelType: modelType, environment: environment)
        let incrementalDecodeConfiguration: IncrementalByteLevelDecodeConfiguration? = needsByteVocabulary
            ? IncrementalByteLevelDecodeConfiguration(
                tokenizerConfig: tokenizerConfig, tokenizerData: data)
            : nil
        return LocalTokenizerBridge(
            upstream, chatTemplate: template, modelType: modelType, tokenIDs: ids,
            promptCacheConfigurations: configurations, environment: environment,
            qwen4Segments: qwen4Segments, gemma4BosToken: gemma4BosToken,
            gemma4OracleHooks: gemma4OracleHooks,
            incrementalDecodeConfiguration: incrementalDecodeConfiguration,
            preparesByteVocabulary: preparesByteVocabulary)
    }

    /// The tokenizer built only from captured bytes: no file is read after the capture.
    public func load(from verified: VerifiedModelArtifacts) async throws -> any MLXLMCommon.Tokenizer {
        try loadVerified(verified, diffusionDirectory: nil)
    }

    private func loadVerified(
        _ verified: VerifiedModelArtifacts, diffusionDirectory: URL?
    ) throws -> any MLXLMCommon.Tokenizer {
        try verified.verifyDigests()
        let configFiles = try ["config.json", "generation_config.json"].compactMap { name in
            try verified.bytes(for: name).map { (name: name, data: $0) }
        }
        let modelType = try verified.parseConfigJSON().modelType
        try Qwen4CompatTokenizer.requireFiles(in: verified, modelType: modelType)
        let jinjaTemplate = try verified.bytes(for: "chat_template.jinja").flatMap {
            try TemplateRenderCheck.parseChatTemplateJinja(data: $0, artifactName: "chat_template.jinja")
        }
        let jsonTemplate = try verified.bytes(for: "chat_template.json").flatMap {
            try TemplateRenderCheck.parseChatTemplateJSON(data: $0, artifactName: "chat_template.json")
        }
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
            guard let parsed = try CapturedTokenizerJSON.object(verified.requiredBytes(for: name))
            else { throw VerifiedModelArtifacts.Failure.unreadableArtifact(name) }
            return parsed
        }
        var tokenizerConfigFields = try fields("tokenizer_config.json")
        if let jsonTemplate {
            tokenizerConfigFields["chat_template"] = jsonTemplate.rawJSONObject
        }
        return try bridge(
            config: Config(tokenizerConfigFields),
            data: FastTokenizerJSON.config(verified.requiredBytes(for: "tokenizer.json"))
                ?? Config(fields("tokenizer.json")),
            template: jinjaTemplate,
            modelType: modelType, configFiles: configFiles)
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

    /// The tokenizer-config `bos_token` string swift-transformers injects into
    /// the chat-template context (`addedTokenAsString`).
    private static func gemma4BosToken(from config: Config) -> String? {
        let key: BinaryDistinctString = "bos_token"
        guard let value = config.dictionary()?[key], !value.isNull() else { return nil }
        if let text = value.string() { return text }
        if let dictionary = value.dictionary() {
            let token = Config(dictionary)
            return token.string() ?? token.content.string()
        }
        return nil
    }
}

/// Test-only seams for the Gemma 4 load-time self-check and verification
/// reference; production passes nil.
final class Gemma4NativeOracleHooks: @unchecked Sendable {
    var selfCheck: ((any Tokenizers.Tokenizer, String, String?) -> Bool)?
    var reference: (([[String: any Sendable]], [[String: any Sendable]]?,
        [String: any Sendable]?, String, any Tokenizers.Tokenizer) -> Result<[Int], Error>)?

    init(
        selfCheck: ((any Tokenizers.Tokenizer, String, String?) -> Bool)? = nil,
        reference: (([[String: any Sendable]], [[String: any Sendable]]?,
            [String: any Sendable]?, String, any Tokenizers.Tokenizer) -> Result<[Int], Error>)? = nil
    ) {
        self.selfCheck = selfCheck
        self.reference = reference
    }
}

/// Tracks Gemma 4 native chat encoder sampling and disables the native route
/// for this tokenizer after a mismatch (`Gemma4NativeChatEncoding`).
final class Gemma4NativeChatState: @unchecked Sendable {
    let mode: PromptContractIdentity.Gemma4NativeEncoderMode
    let bosToken: String?
    let verificationInterval: Int
    private let lock = NSLock()
    private var disabled: Bool
    private var served = 0

    init(
        mode: PromptContractIdentity.Gemma4NativeEncoderMode, bosToken: String?,
        verificationInterval: Int, disabled: Bool = false
    ) {
        self.mode = mode
        self.bosToken = bosToken
        self.verificationInterval = verificationInterval
        self.disabled = disabled
    }

    var isDisabled: Bool { lock.withLock { disabled } }

    func disable() { lock.withLock { disabled = true } }

    /// Records one served prompt (native in `on` mode, swift-jinja in `shadow`
    /// mode) and returns whether it is sampled for comparison.
    func recordServed() -> (index: Int, sample: Bool) {
        lock.withLock {
            served += 1
            let index = served
            let sample =
                !disabled && verificationInterval > 0
                && (index <= Gemma4NativeChatEncoding.verifiedFirstPrompts
                    || index % verificationInterval == 0)
            return (index, sample)
        }
    }
}

/// Token-array oracle and load-time self-check for the Gemma 4 native encoder:
/// the unchanged swift-jinja path through swift-transformers on
/// `TemplateRenderStack` versus the native render + `encode(addSpecialTokens:
/// false)`.
private enum Gemma4NativeOracle {
    static func nativeTokens(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?, bosToken: String?,
        upstream: any Tokenizers.Tokenizer
    ) -> [Int]? {
        guard let rendered = try? Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools, additionalContext: additionalContext, bosToken: bosToken)
        else { return nil }
        return upstream.encode(text: rendered, addSpecialTokens: false)
    }

    static func reference(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?, template: String,
        upstream: any Tokenizers.Tokenizer
    ) -> Result<[Int], Error> {
        Result {
            try TemplateRenderStack.run {
                try upstream.applyChatTemplate(
                    messages: messages, chatTemplate: .literal(template), addGenerationPrompt: true,
                    truncation: false, maxLength: nil, tools: tools, additionalContext: additionalContext)
            }
        }
    }

    /// Fixed valid probes (system/user/tools/tool history/thinking/content
    /// parts): native token IDs must equal the unchanged template's IDs.
    static func selfCheck(
        upstream: any Tokenizers.Tokenizer, template: String, bosToken: String?
    ) -> Bool {
        let tool: [String: any Sendable] = [
            "type": "function",
            "function": [
                "name": "lookup",
                "description": "Look a value up.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "key": [
                            "type": "string", "description": "Key.",
                            "enum": ["a", "b"],
                        ] as [String: any Sendable],
                        "limit": ["type": "integer"] as [String: any Sendable],
                    ] as [String: any Sendable],
                    "required": ["key"],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ]
        let probes: [([[String: any Sendable]], [[String: any Sendable]]?, [String: any Sendable]?)] = [
            (
                [
                    ["role": "system", "content": "You are a helpful assistant."],
                    ["role": "user", "content": "Hello there."],
                ], nil, ["enable_thinking": true]
            ),
            (
                [
                    ["role": "user", "content": "Find the value."],
                    ["role": "assistant", "content": NSNull(), "tool_calls": [[
                        "id": "call_1", "type": "function",
                        "function": ["name": "lookup", "arguments": ["key": "a", "limit": 2] as [String: any Sendable]] as [String: any Sendable],
                    ] as [String: any Sendable]]],
                    ["role": "tool", "tool_call_id": "call_1", "name": "lookup", "content": #"{"value":"ok"}"#],
                    ["role": "assistant", "content": "The value is ok."],
                    ["role": "user", "content": "Thanks."],
                ], [tool], nil
            ),
            (
                [
                    ["role": "system", "content": [["type": "text", "text": "Use tools. "]] as [any Sendable]],
                    ["role": "user", "content": [
                        ["type": "text", "text": "Describe this. "],
                        ["type": "image"],
                    ] as [any Sendable]],
                ], nil, ["enable_thinking": false]
            ),
            (
                [
                    ["role": "user", "content": "Run it."],
                    ["role": "assistant", "content": "Calling.", "reasoning_content": "Think.",
                     "tool_calls": [[
                        "id": "call_2", "type": "function",
                        "function": ["name": "lookup", "arguments": ["key": "b"] as [String: any Sendable]] as [String: any Sendable],
                     ] as [String: any Sendable]]],
                    ["role": "tool", "tool_call_id": "call_2", "content": ["type": "text", "text": "done"] as [String: any Sendable]],
                ], nil, ["enable_thinking": true]
            ),
        ]
        for (messages, tools, context) in probes {
            let sanitizedMessages = sanitizeJinjaMessages(messages)
            let sanitizedTools = ChatTemplateFixes.sanitizeTools(tools)
            guard let native = nativeTokens(
                messages: sanitizedMessages, tools: sanitizedTools, additionalContext: context,
                bosToken: bosToken, upstream: upstream)
            else { return false }
            switch reference(
                messages: sanitizedMessages, tools: sanitizedTools, additionalContext: context,
                template: template, upstream: upstream)
            {
            case .success(let expected) where expected == native: continue
            default: return false
            }
        }
        return true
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
    /// Linear-time rewritten form of `chatTemplate` (`ChatTemplateLoopRewrites`)
    /// used on unscoped/cold renders so requests with `promptCacheScope == nil`
    /// never revert to O(M²) quadratic Gemma 4 / GPT-OSS Jinja loops.
    private let linearChatTemplate: String?
    private let environment: [String: String]
    private let modelType: String?
    /// The family's own filters (Nemotron's, Muse Glimmer's), which every
    /// render uses (`ReferenceTemplateFilters`).
    private let referenceFilters: [String: any Sendable]?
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
    /// Gemma 4's opt-in native chat renderer (`Gemma4NativeChatEncoding`):
    /// off outdoors; `shadow` compares off-path while swift-jinja serves; `on`
    /// serves the native renderer only for `gemma4`/`gemma4_text` whose raw
    /// served template hashes to the pinned artifact, after a load-time token
    /// self-check.
    private let gemma4NativeMode: PromptContractIdentity.Gemma4NativeEncoderMode
    private let gemma4NativeState: Gemma4NativeChatState?
    private let gemma4BosToken: String?
    private let gemma4OracleHooks: Gemma4NativeOracleHooks?
    private let incrementalDecodeConfiguration: IncrementalByteLevelDecodeConfiguration?
    private let preparedByteVocabulary: PreparedByteVocabulary?

    init(
        _ upstream: any Tokenizers.Tokenizer, chatTemplate: String?, modelType: String?, tokenIDs: TokenIDs,
        promptCacheConfigurations: PromptTokenCache.Configurations?, environment: [String: String],
        qwen4Segments: Qwen4DualSegmentTokenizer? = nil, gemma4BosToken: String? = nil,
        gemma4OracleHooks: Gemma4NativeOracleHooks? = nil,
        incrementalDecodeConfiguration: IncrementalByteLevelDecodeConfiguration? = nil,
        preparesByteVocabulary: Bool = false
    ) {
        self.upstream = upstream
        self.environment = environment
        self.tokenIDs = tokenIDs
        self.qwen4Segments = qwen4Segments
        self.gemma4BosToken = gemma4BosToken
        self.gemma4OracleHooks = gemma4OracleHooks
        self.incrementalDecodeConfiguration = incrementalDecodeConfiguration
        let normalizedTemplate = chatTemplate.map {
            HFTemplateFilters.bindingFilters(
                in: NemotronTemplateFilters.bindingFilters(
                    in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls($0)), modelType: modelType),
                modelType: modelType, environment: environment)
        }
        let nativeMode = Gemma4NativeChatEncoding.mode(environment: environment)
        let nativeEligible = nativeMode != .off
            && Gemma4NativeChatEncoding.applies(modelType: modelType, enabled: true)
            && chatTemplate.map(Gemma4NativeChatEncoder.supportsTemplate) == true
        if nativeEligible, let normalizedTemplate {
            let passed = gemma4OracleHooks?.selfCheck?(
                upstream, normalizedTemplate, gemma4BosToken)
                ?? Gemma4NativeOracle.selfCheck(
                    upstream: upstream, template: normalizedTemplate, bosToken: gemma4BosToken)
            if !passed {
                ProviderLogger(
                    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "gemma4-native-chat"
                ).error("Gemma 4 native chat encoder self-check disagreed; using swift-jinja for this tokenizer")
            }
            gemma4NativeMode = nativeMode
            gemma4NativeState = Gemma4NativeChatState(
                mode: nativeMode, bosToken: gemma4BosToken,
                verificationInterval: Gemma4NativeChatEncoding.verificationInterval(environment: environment),
                disabled: !passed)
        } else {
            gemma4NativeMode = .off
            gemma4NativeState = nil
        }
        self.qwen4SegmentCache = qwen4Segments != nil
            && Qwen4SegmentTokenCache.enabledInProcess
            && Qwen4SegmentTokenCache.enabled(environment: environment)
            ? Qwen4SegmentTokenCache(ttl: PromptTokenCachePolicy.ttl(environment: environment)) : nil
        heldBackBytes = Self.byteTokens(heldBackBy: upstream)
        if preparesByteVocabulary, let incrementalDecodeConfiguration {
            // Requests of other threads read the same tokenizer.
            nonisolated(unsafe) let upstream = upstream
            let heldBackBytesEmpty = heldBackBytes.isEmpty
            preparedByteVocabulary = PreparedByteVocabulary {
                incrementalDecodeConfiguration.makeVocabulary(
                    upstream: upstream, heldBackBytesEmpty: heldBackBytesEmpty)
            }
        } else {
            preparedByteVocabulary = nil
        }
        self.chatTemplate = normalizedTemplate
        self.modelType = modelType
        referenceFilters = ReferenceTemplateFilters.additionalContext(modelType: modelType)
        transformersBinding = HFTemplateFilters.bindingContext(modelType: modelType, environment: environment)
        if let promptCacheConfigurations, let template = self.chatTemplate,
            let pretrained = upstream as? PreTrainedTokenizer
        {
            promptTokenCache = PromptTokenCache(
                upstream: pretrained, configurations: promptCacheConfigurations,
                chatTemplate: template,
                selfCheckContext: referenceFilters ?? transformersBinding,
                environment: environment)
        } else {
            promptTokenCache = nil
        }
        if let template = self.chatTemplate, ChatTemplateLoopRewrites.unscopedEnabled(environment: environment) {
            let rewrite = ChatTemplateLoopRewrites.apply(to: template)
            // A partial Gemma scan can have side effects after its matched
            // block. Only admit the complete, differentially tested families.
            if rewrite.applied == [ChatTemplateLoopRewrites.gptOSSFutureFinalScan.name]
                || rewrite.applied == [ChatTemplateLoopRewrites.gemma4PreviousTurnRole.name,
                                       ChatTemplateLoopRewrites.gemma4ToolResponseScan.name] {
                if let promptTokenCache {
                    // Respect PromptTokenCache's load-time self-check; runtime
                    // renders also verify `promptTokenCache.isActive` so any
                    // background verification failure reverts to `chatTemplate`.
                    linearChatTemplate = promptTokenCache.templateLoopRewrites.isEmpty ? nil : rewrite.template
                } else {
                    // When PromptTokenCache is unavailable/disabled, run an exact
                    // load-time self-check comparing token IDs before admitting
                    // the rewritten template for unscoped renders.
                    let checkContext = referenceFilters ?? transformersBinding
                    linearChatTemplate = Self.loopRewriteSelfCheckPasses(
                        upstream: upstream, original: template, rewritten: rewrite.template,
                        additionalContext: checkContext) ? rewrite.template : nil
                }
            } else {
                linearChatTemplate = nil
            }
        } else {
            linearChatTemplate = nil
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

    /// Runs `body` on the 16 MiB `TemplateRenderStack` worker pool whenever
    /// tool schemas or tool-call/tool-response messages are present (both can
    /// recurse deeply in Jinja macros such as Gemma 4's `format_parameters` and
    /// `format_argument` up to `JSONNestingLimit` = 64 levels); skips the stack
    /// hop on plain message-only prompts.
    private func withRenderStackIfNeeded<Value>(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        _ body: () throws -> Value
    ) throws -> Value {
        let hasTools = tools?.isEmpty == false
        let hasToolMessages = !hasTools && messages.contains { message in
            if message["tool_calls"] != nil { return true }
            return (message["role"] as? String) == "tool"
        }
        guard hasTools || hasToolMessages else {
            return try body()
        }
        return try TemplateRenderStack.run(body)
    }

    /// Exact load-time self-check used when `PromptTokenCache` is nil: verifies
    /// the linear-time rewrite produces identical token IDs to the original
    /// template on a multi-turn tool-call conversation before admitting it.
    private static func loopRewriteSelfCheckPasses(
        upstream: any Tokenizers.Tokenizer,
        original: String,
        rewritten: String,
        additionalContext: [String: any Sendable]?
    ) -> Bool {
        let sampleMessages: [[String: any Sendable]] = [
            ["role": "system", "content": "Be concise."],
            ["role": "user", "content": "Check weather."],
            [
                "role": "assistant",
                "content": "",
                "tool_calls": [[
                    "id": "call_1",
                    "type": "function",
                    "function": [
                        "name": "get_weather",
                        "arguments": ["city": "Paris"] as [String: any Sendable],
                    ] as [String: any Sendable],
                ] as [String: any Sendable]],
            ],
            ["role": "tool", "tool_call_id": "call_1", "content": "Sunny"],
            ["role": "assistant", "content": "It is sunny."],
            ["role": "user", "content": "Thanks."],
        ]
        return TemplateRenderStack.run {
            guard let expected = try? upstream.applyChatTemplate(
                messages: sampleMessages,
                chatTemplate: .literal(original),
                addGenerationPrompt: true,
                truncation: false,
                maxLength: nil,
                tools: nil,
                additionalContext: additionalContext
            ),
            let actual = try? upstream.applyChatTemplate(
                messages: sampleMessages,
                chatTemplate: .literal(rewritten),
                addGenerationPrompt: true,
                truncation: false,
                maxLength: nil,
                tools: nil,
                additionalContext: additionalContext
            ) else {
                return false
            }
            return expected == actual
        }
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        if let qwen4Segments {
            // Native non-Jinja encoder: skip the 16 MiB TemplateRenderStack OS
            // thread spawn & semaphore wait on every prompt.
            return try Qwen4NativeChatEncoding.tokens(
                messages: messages, tools: tools, additionalContext: additionalContext, tokenizer: qwen4Segments)
        }
        if gemma4NativeMode != .off {
            let context = effectiveContext(additionalContext)
            if let tokens = try gemma4NativeTokens(
                messages: messages, tools: tools, context: context, scope: nil)
            {
                return tokens
            }
            let served = try withRenderStackIfNeeded(messages: messages, tools: tools) {
                try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
            }
            scheduleGemma4ShadowCompare(
                messages: messages, tools: tools, context: context, servedTokens: served)
            return served
        }
        return try withRenderStackIfNeeded(messages: messages, tools: tools) {
            try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
        }
    }

    /// Gemma 4's native route for `on` mode: nil when off, shadow, disabled,
    /// declined, or a synchronous sampled verification disagreed (caller then
    /// falls back to the unchanged template path). Schedules sampled
    /// verification after the first prompts.
    private func gemma4NativeTokens(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        context: [String: any Sendable]?, scope: String?
    ) throws -> [Int]? {
        guard gemma4NativeMode == .on, let state = gemma4NativeState, !state.isDisabled else {
            return nil
        }
        guard let rendered = try? Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools, additionalContext: context, bosToken: gemma4BosToken)
        else { return nil }
        let tokens: [Int]
        if let scope, let promptTokenCache,
            let cached = promptTokenCache.applyChatTemplate(
                rendered: rendered, messages: messages, tools: tools, additionalContext: context, scope: scope)
        {
            tokens = cached
        } else {
            tokens = upstream.encode(text: rendered, addSpecialTokens: false)
        }
        let sample = state.recordServed()
        guard sample.sample else { return tokens }
        if sample.index <= Gemma4NativeChatEncoding.verifiedFirstPrompts {
            guard let template = chatTemplate else { return tokens }
            switch oracleReference(
                messages: messages, tools: tools, additionalContext: context, template: template)
            {
            case .success(let expected) where expected == tokens:
                return tokens
            default:
                state.disable()
                ProviderLogger(
                    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "gemma4-native-chat"
                ).error("Gemma 4 native chat encoder disagreed with swift-jinja; using swift-jinja for this tokenizer")
                return nil
            }
        }
        scheduleGemma4NativeVerify(
            messages: messages, tools: tools, context: context, nativeTokens: tokens, state: state)
        return tokens
    }

    /// `shadow` mode: swift-jinja serves every prompt; compare the native
    /// token array off-path on sampled prompts and log any disagreement.
    private func scheduleGemma4ShadowCompare(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        context: [String: any Sendable]?, servedTokens: [Int]
    ) {
        guard gemma4NativeMode == .shadow, let state = gemma4NativeState, !state.isDisabled,
            state.verificationInterval > 0
        else { return }
        guard state.recordServed().sample else { return }
        let bosToken = gemma4BosToken
        let bridge = self
        Task.detached(priority: .background) {
            guard let native = Gemma4NativeOracle.nativeTokens(
                messages: messages, tools: tools, additionalContext: context, bosToken: bosToken,
                upstream: bridge.upstream)
            else { return }
            if native != servedTokens {
                state.disable()
                ProviderLogger(
                    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "gemma4-native-chat"
                ).error("Gemma 4 native chat encoder shadow mismatch against swift-jinja; comparisons disabled for this tokenizer")
            }
        }
    }

    private func oracleReference(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?, template: String
    ) -> Result<[Int], Error> {
        if let override = gemma4OracleHooks?.reference {
            return override(messages, tools, additionalContext, template, upstream)
        }
        return Gemma4NativeOracle.reference(
            messages: messages, tools: tools, additionalContext: additionalContext, template: template,
            upstream: upstream)
    }

    /// `on` mode sampled background verification: disable the native route for
    /// this tokenizer if swift-jinja disagrees with the served token array.
    private func scheduleGemma4NativeVerify(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        context: [String: any Sendable]?, nativeTokens: [Int], state: Gemma4NativeChatState
    ) {
        guard let template = chatTemplate else { return }
        let bridge = self
        Task.detached(priority: .background) {
            guard !state.isDisabled else { return }
            switch bridge.oracleReference(
                messages: messages, tools: tools, additionalContext: context, template: template)
            {
            case .success(let expected) where expected == nativeTokens:
                return
            default:
                state.disable()
                ProviderLogger(
                    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "gemma4-native-chat"
                ).error("Gemma 4 native chat encoder verification disagreed; using swift-jinja for this tokenizer")
            }
        }
    }

    /// The template's tokens, rendered on the calling thread (already on the
    /// `TemplateRenderStack` worker pool whenever tools or tool messages are present).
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
        // If PromptTokenCache's background verification later disabled reuse,
        // revert unscoped renders to the unmodified `chatTemplate` as well.
        let useLinearTemplate = promptTokenCache == nil || promptTokenCache?.isActive == true
        let activeTemplate = (useLinearTemplate ? linearChatTemplate : nil) ?? chatTemplate
        do {
            if let template = activeTemplate {
                return try upstream.applyChatTemplate(
                    messages: messages,
                    chatTemplate: .literal(template),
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
        try applyChatTemplate(
            messages: messages, tools: tools, additionalContext: additionalContext,
            promptCacheScope: promptCacheScope, carriedPromptTokens: nil)
    }

    /// Scoped render + tokenize; a carried token array that verifies the
    /// rendered prompt's SHA-256 skips tokenization.
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        promptCacheScope: String,
        carriedPromptTokens: SealedPromptTokenCarry?
    ) throws -> [Int] {
        if let qwen4Segments {
            // Native non-Jinja encoder: skip the 16 MiB TemplateRenderStack OS
            // thread spawn & semaphore wait on every prompt.
            if let qwen4SegmentCache {
                return try Qwen4NativeChatEncoding.tokens(
                    messages: messages, tools: tools, additionalContext: additionalContext,
                    tokenizer: qwen4SegmentCache.scoped(qwen4Segments, scope: promptCacheScope))
            }
            return try Qwen4NativeChatEncoding.tokens(
                messages: messages, tools: tools, additionalContext: additionalContext,
                tokenizer: qwen4Segments)
        }
        let context = effectiveContext(additionalContext)
        if gemma4NativeMode != .off {
            if let tokens = try gemma4NativeTokens(
                messages: messages, tools: tools, context: context, scope: promptCacheScope)
            {
                return tokens
            }
        }
        let served = try withRenderStackIfNeeded(messages: messages, tools: tools) {
            if let promptTokenCache, let resolved = promptTokenCache.applyChatTemplate(
                messages: messages, tools: tools,
                additionalContext: context, scope: promptCacheScope,
                carried: carriedPromptTokens,
                isKnownTokenID: { [upstream] id in upstream.convertIdToToken(id) != nil })
            {
                return resolved.tokens
            }
            return try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
        }
        if gemma4NativeMode != .off {
            scheduleGemma4ShadowCompare(
                messages: messages, tools: tools, context: context, servedTokens: served)
        }
        return served
    }

    private func effectiveContext(_ additionalContext: [String: any Sendable]?) -> [String: any Sendable]? {
        var effectiveContext = additionalContext ?? [:]
        if let filters = referenceFilters {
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
        if gemma4NativeMode == .on, let state = gemma4NativeState, !state.isDisabled,
            Gemma4NativeChatEncoding.applies(modelType: modelType, enabled: true),
            Gemma4NativeChatEncoder.supportsTemplate(chatTemplate),
            let rendered = try? Gemma4NativeChatEncoder.render(
                messages: messages, tools: tools, additionalContext: additionalContext,
                bosToken: gemma4BosToken)
        {
            return upstream.encode(text: rendered, addSpecialTokens: false)
        }
        do {
            let normalized = normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(chatTemplate))
            return try withRenderStackIfNeeded(messages: messages, tools: tools) {
                try upstream.applyChatTemplate(
                    messages: messages,
                    chatTemplate: .literal(normalized),
                    addGenerationPrompt: true, truncation: false, maxLength: nil,
                    tools: tools, additionalContext: additionalContext)
            }
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

extension LocalTokenizerBridge: ByteLevelDetokenizationProviding {
    func byteLevelDetokenizationVocabulary() -> ByteLevelDetokenizationVocabulary? {
        if let preparedByteVocabulary { return preparedByteVocabulary.value() }
        guard let incrementalDecodeConfiguration else { return nil }
        return incrementalDecodeConfiguration.makeVocabulary(
            upstream: upstream, heldBackBytesEmpty: heldBackBytes.isEmpty)
    }
}
