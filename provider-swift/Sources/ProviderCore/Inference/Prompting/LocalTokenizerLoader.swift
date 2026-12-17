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

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    public func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let modelType = ModelScanner.parseConfigJSON(
            at: directory.appendingPathComponent("config.json")).modelType
        // A Qwen4 MoE snapshot without its compat tokenizer and template
        // fails here, before a remote-code class name reaches the tokenizer.
        try Qwen4CompatTokenizer.requireFiles(in: directory, modelType: modelType)
        let upstream: any Tokenizers.Tokenizer
        var configurations: PromptTokenCache.Configurations?
        var qwen4Segments: Qwen4DualSegmentTokenizer?
        if let inputs = try DiffusionGemmaTokenizerConfiguration.load(from: directory) {
            upstream = try PreTrainedTokenizer(
                tokenizerConfig: .init(inputs.configurationDictionary()),
                tokenizerData: .init(inputs.dataDictionary()))
        } else {
            // The steps of `AutoTokenizer.from(modelFolder:)`, with decode cleanup
            // resolved and the configurations kept for the prompt token cache.
            let hub = LanguageModelConfigurationFromHub(modelFolder: directory)
            guard let published = try await hub.tokenizerConfig else {
                throw Tokenizers.TokenizerError.missingConfig
            }
            let tokenizerConfig = Qwen4CompatTokenizer.resolvingTokenizerClass(
                Self.resolvingDecodeCleanup(published), modelType: modelType)
            let tokenizerData = try await hub.tokenizerData
            upstream = try PreTrainedTokenizer(tokenizerConfig: tokenizerConfig, tokenizerData: tokenizerData)
            if Qwen4NativeChatEncoding.applies(modelType: modelType) {
                qwen4Segments = try Qwen4NativeChatEncoding.segmentTokenizer(
                    structure: upstream, tokenizerConfig: tokenizerConfig, tokenizerData: tokenizerData)
            }
            if PromptTokenCachePolicy.isEnabled(environment: environment) {
                configurations = .init(tokenizerConfig: tokenizerConfig, tokenizerData: tokenizerData)
            }
        }
        let templateURL = directory.appendingPathComponent("chat_template.jinja")
        let chatTemplate: String?
        if FileManager.default.fileExists(atPath: templateURL.path) {
            chatTemplate = try String(contentsOf: templateURL, encoding: .utf8)
        } else {
            chatTemplate = nil
        }
        return LocalTokenizerBridge(
            upstream, chatTemplate: chatTemplate, modelType: modelType,
            promptCacheConfigurations: qwen4Segments == nil ? configurations : nil, environment: environment,
            qwen4Segments: qwen4Segments)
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

/// Adapter that satisfies `MLXLMCommon.Tokenizer` by forwarding to the
/// `swift-transformers` Tokenizer. The underlying type is a class instance
/// from a third-party library that doesn't conform to `Sendable`; we wrap
/// it as `@unchecked Sendable` because every concrete tokenizer in the
/// library is internally thread-safe (read-only after construction).
private struct LocalTokenizerBridge: @unchecked Sendable, MLXLMCommon.Tokenizer, PromptTokenCaching {
    private let upstream: any Tokenizers.Tokenizer
    private let chatTemplate: String?
    /// Linear-time rewritten form of `chatTemplate` (`ChatTemplateLoopRewrites`)
    /// used on unscoped/cold renders so requests with `promptCacheScope == nil`
    /// never revert to O(M²) quadratic Gemma 4 / GPT-OSS Jinja loops.
    private let linearChatTemplate: String?
    private let environment: [String: String]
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
        _ upstream: any Tokenizers.Tokenizer, chatTemplate: String?, modelType: String?,
        promptCacheConfigurations: PromptTokenCache.Configurations?, environment: [String: String],
        qwen4Segments: Qwen4DualSegmentTokenizer? = nil
    ) {
        self.upstream = upstream
        self.environment = environment
        self.qwen4Segments = qwen4Segments
        self.qwen4SegmentCache = qwen4Segments != nil
            && Qwen4SegmentTokenCache.enabledInProcess
            && Qwen4SegmentTokenCache.enabled(environment: environment)
            ? Qwen4SegmentTokenCache(ttl: PromptTokenCachePolicy.ttl(environment: environment)) : nil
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
                    let checkContext = nemotronFilters ?? transformersBinding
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

    /// swift-transformers' `ByteFallbackDecoder` releases `<0xHH>` tokens only when a later
    /// token arrives, so a decode ending in them drops them and shows nothing pending: Gemma 4
    /// lost a reply's last character outside its vocabulary, and `DetokenizerV2` could restart
    /// its segment inside one. A partial run reads as U+FFFD, which `DetokenizerV2` holds back.
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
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
        upstream.convertIdToToken(id)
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
        return try withRenderStackIfNeeded(messages: messages, tools: tools) {
            try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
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
        return try withRenderStackIfNeeded(messages: messages, tools: tools) {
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
