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
    private let gemma4Hooks: Gemma4NativeChatHooks

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(environment: environment, gemma4Hooks: .live)
    }

    /// Test seam for the Gemma 4 native encoder's load-time self-check and
    /// runtime token-array verification; production keeps `.live`.
    init(environment: [String: String], gemma4Hooks: Gemma4NativeChatHooks) {
        self.environment = environment
        self.gemma4Hooks = gemma4Hooks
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
        var gemma4BosToken: String?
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
            if Gemma4NativeChatEncoding.mode(environment: environment) != .off,
                Gemma4NativeChatEncoding.applies(modelType: modelType, enabled: true)
            {
                gemma4BosToken = Self.gemma4BosToken(from: tokenizerConfig)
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
            qwen4Segments: qwen4Segments, gemma4BosToken: gemma4BosToken, gemma4Hooks: gemma4Hooks)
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

/// Tracks Gemma 4 native chat encoder sampling and disables the native route
/// for this tokenizer after a mismatch (`Gemma4NativeChatEncoding`).
final class Gemma4NativeChatState: @unchecked Sendable {
    let mode: PromptContractIdentity.Gemma4NativeEncoderMode
    let bosToken: String?
    let verificationInterval: Int
    private let lock = NSLock()
    private var disabled: Bool
    private var served = 0
    private let onDisable: (@Sendable () -> Void)?

    init(
        mode: PromptContractIdentity.Gemma4NativeEncoderMode, bosToken: String?,
        verificationInterval: Int, disabled: Bool = false,
        onDisable: (@Sendable () -> Void)? = nil
    ) {
        self.mode = mode
        self.bosToken = bosToken
        self.verificationInterval = verificationInterval
        self.disabled = disabled
        self.onDisable = onDisable
    }

    var isDisabled: Bool { lock.withLock { disabled } }

    func disable() {
        let changed = lock.withLock { () -> Bool in
            if disabled { return false }
            disabled = true
            return true
        }
        if changed { onDisable?() }
    }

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
        template: Gemma4NativeChatEncoder.ServedTemplate,
        upstream: any Tokenizers.Tokenizer
    ) -> [Int]? {
        guard let rendered = try? Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools, additionalContext: additionalContext, bosToken: bosToken,
            template: template)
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
        upstream: any Tokenizers.Tokenizer, template: String, bosToken: String?,
        servedTemplate: Gemma4NativeChatEncoder.ServedTemplate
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
                bosToken: bosToken, template: servedTemplate, upstream: upstream)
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

/// Injectable seams for the Gemma 4 native encoder's token-array oracle: the
/// load-time self-check and the runtime reference/native comparison. `.live`
/// runs the unchanged swift-jinja reference and native tokenizer; tests swap
/// closures to force self-check failure or token-array disagreements without
/// environment keys.
struct Gemma4NativeChatHooks: Sendable {
    struct SelfCheckRequest: @unchecked Sendable {
        let upstream: any Tokenizers.Tokenizer
        let template: String
        let bosToken: String?
        let servedTemplate: Gemma4NativeChatEncoder.ServedTemplate
    }

    struct RuntimeRequest: @unchecked Sendable {
        let upstream: any Tokenizers.Tokenizer
        let messages: [[String: any Sendable]]
        let tools: [[String: any Sendable]]?
        let additionalContext: [String: any Sendable]?
        let template: String
        let bosToken: String?
        let servedTemplate: Gemma4NativeChatEncoder.ServedTemplate
    }

    let selfCheck: @Sendable (SelfCheckRequest) -> Bool
    let nativeTokens: @Sendable (RuntimeRequest) -> [Int]?
    let reference: @Sendable (RuntimeRequest) -> Result<[Int], Error>
    /// Runs once when the bridge disables the native route after a mismatch.
    let didDisable: @Sendable () -> Void

    init(
        selfCheck: @escaping @Sendable (SelfCheckRequest) -> Bool,
        nativeTokens: @escaping @Sendable (RuntimeRequest) -> [Int]?,
        reference: @escaping @Sendable (RuntimeRequest) -> Result<[Int], Error>,
        didDisable: @escaping @Sendable () -> Void = {}
    ) {
        self.selfCheck = selfCheck
        self.nativeTokens = nativeTokens
        self.reference = reference
        self.didDisable = didDisable
    }

    static let live = Gemma4NativeChatHooks(
        selfCheck: { request in
            Gemma4NativeOracle.selfCheck(
                upstream: request.upstream, template: request.template,
                bosToken: request.bosToken, servedTemplate: request.servedTemplate)
        },
        nativeTokens: { request in
            Gemma4NativeOracle.nativeTokens(
                messages: request.messages, tools: request.tools,
                additionalContext: request.additionalContext, bosToken: request.bosToken,
                template: request.servedTemplate, upstream: request.upstream)
        },
        reference: { request in
            Gemma4NativeOracle.reference(
                messages: request.messages, tools: request.tools,
                additionalContext: request.additionalContext, template: request.template,
                upstream: request.upstream)
        })
}

/// Adapter that satisfies `MLXLMCommon.Tokenizer` by forwarding to the
/// `swift-transformers` Tokenizer. The underlying type is a class instance
/// from a third-party library that doesn't conform to `Sendable`; we wrap
/// it as `@unchecked Sendable` because every concrete tokenizer in the
/// library is internally thread-safe (read-only after construction).
private struct LocalTokenizerBridge: @unchecked Sendable, MLXLMCommon.Tokenizer, PromptTokenCaching {
    private let upstream: any Tokenizers.Tokenizer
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
    /// Gemma 4's opt-in native chat renderer (`Gemma4NativeChatEncoding`):
    /// off outdoors; `shadow` compares off-path while swift-jinja serves; `on`
    /// serves the native renderer only for `gemma4`/`gemma4_text` whose raw
    /// served template hashes to a pinned artifact, after a load-time token
    /// self-check.
    private let gemma4NativeMode: PromptContractIdentity.Gemma4NativeEncoderMode
    private let gemma4NativeState: Gemma4NativeChatState?
    private let gemma4BosToken: String?
    /// The served template variant selected from the raw `chat_template.jinja`
    /// (`nil` when off or the raw hash is not pinned).
    private let gemma4Template: Gemma4NativeChatEncoder.ServedTemplate?
    private let gemma4Hooks: Gemma4NativeChatHooks

    init(
        _ upstream: any Tokenizers.Tokenizer, chatTemplate: String?, modelType: String?,
        promptCacheConfigurations: PromptTokenCache.Configurations?, environment: [String: String],
        qwen4Segments: Qwen4DualSegmentTokenizer? = nil, gemma4BosToken: String? = nil,
        gemma4Hooks: Gemma4NativeChatHooks = .live
    ) {
        self.upstream = upstream
        self.qwen4Segments = qwen4Segments
        self.gemma4BosToken = gemma4BosToken
        self.gemma4Hooks = gemma4Hooks
        let normalizedTemplate = chatTemplate.map {
            HFTemplateFilters.bindingFilters(
                in: NemotronTemplateFilters.bindingFilters(
                    in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls($0)), modelType: modelType),
                modelType: modelType, environment: environment)
        }
        let nativeMode = Gemma4NativeChatEncoding.mode(environment: environment)
        var nativeTemplate: Gemma4NativeChatEncoder.ServedTemplate?
        if nativeMode != .off, Gemma4NativeChatEncoding.applies(modelType: modelType, enabled: true) {
            nativeTemplate = chatTemplate.flatMap(Gemma4NativeChatEncoder.template(for:))
        }
        if let nativeTemplate, let normalizedTemplate {
            let passed = gemma4Hooks.selfCheck(
                Gemma4NativeChatHooks.SelfCheckRequest(
                    upstream: upstream, template: normalizedTemplate, bosToken: gemma4BosToken,
                    servedTemplate: nativeTemplate))
            if !passed {
                ProviderLogger(
                    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "gemma4-native-chat"
                ).error("Gemma 4 native chat encoder self-check disagreed; using swift-jinja for this tokenizer")
            }
            gemma4NativeMode = nativeMode
            gemma4NativeState = Gemma4NativeChatState(
                mode: nativeMode, bosToken: gemma4BosToken,
                verificationInterval: Gemma4NativeChatEncoding.verificationInterval(environment: environment),
                disabled: !passed, onDisable: gemma4Hooks.didDisable)
            gemma4Template = nativeTemplate
        } else {
            gemma4NativeMode = .off
            gemma4NativeState = nil
            gemma4Template = nil
        }
        self.qwen4SegmentCache = qwen4Segments != nil
            && Qwen4SegmentTokenCache.enabledInProcess
            && Qwen4SegmentTokenCache.enabled(environment: environment)
            ? Qwen4SegmentTokenCache(ttl: PromptTokenCachePolicy.ttl(environment: environment)) : nil
        heldBackBytes = Self.byteTokens(heldBackBy: upstream)
        self.chatTemplate = normalizedTemplate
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
            let served = try TemplateRenderStack.run {
                try renderedTokens(messages: messages, tools: tools, additionalContext: additionalContext)
            }
            scheduleGemma4ShadowCompare(
                messages: messages, tools: tools, context: context, servedTokens: served)
            return served
        }
        return try TemplateRenderStack.run {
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
        guard gemma4NativeMode == .on, let state = gemma4NativeState, !state.isDisabled,
            let servedTemplate = gemma4Template
        else { return nil }
        guard let rendered = try? Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools, additionalContext: context, bosToken: gemma4BosToken,
            template: servedTemplate)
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
            let hooks = gemma4Hooks
            switch hooks.reference(Gemma4NativeChatHooks.RuntimeRequest(
                upstream: upstream, messages: messages, tools: tools, additionalContext: context,
                template: template, bosToken: gemma4BosToken, servedTemplate: servedTemplate))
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
            messages: messages, tools: tools, context: context, nativeTokens: tokens, state: state,
            servedTemplate: servedTemplate)
        return tokens
    }

    /// `shadow` mode: swift-jinja serves every prompt; compare the native
    /// token array off-path on sampled prompts and log any disagreement.
    private func scheduleGemma4ShadowCompare(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        context: [String: any Sendable]?, servedTokens: [Int]
    ) {
        guard gemma4NativeMode == .shadow, let state = gemma4NativeState, !state.isDisabled,
            state.verificationInterval > 0, let servedTemplate = gemma4Template, let template = chatTemplate
        else { return }
        guard state.recordServed().sample else { return }
        let hooks = gemma4Hooks
        let request = Gemma4NativeChatHooks.RuntimeRequest(
            upstream: upstream, messages: messages, tools: tools, additionalContext: context,
            template: template, bosToken: gemma4BosToken, servedTemplate: servedTemplate)
        Task.detached(priority: .background) {
            guard let native = hooks.nativeTokens(request) else { return }
            if native != servedTokens {
                state.disable()
                ProviderLogger(
                    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "gemma4-native-chat"
                ).error("Gemma 4 native chat encoder shadow mismatch against swift-jinja; comparisons disabled for this tokenizer")
            }
        }
    }

    /// `on` mode sampled background verification: disable the native route for
    /// this tokenizer if swift-jinja disagrees with the served token array.
    private func scheduleGemma4NativeVerify(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        context: [String: any Sendable]?, nativeTokens: [Int], state: Gemma4NativeChatState,
        servedTemplate: Gemma4NativeChatEncoder.ServedTemplate
    ) {
        guard let template = chatTemplate else { return }
        let hooks = gemma4Hooks
        let request = Gemma4NativeChatHooks.RuntimeRequest(
            upstream: upstream, messages: messages, tools: tools, additionalContext: context,
            template: template, bosToken: gemma4BosToken, servedTemplate: servedTemplate)
        Task.detached(priority: .background) {
            guard !state.isDisabled else { return }
            switch hooks.reference(request) {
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
        let served = try TemplateRenderStack.run {
            if let promptTokenCache, let tokens = promptTokenCache.applyChatTemplate(
                messages: messages, tools: tools,
                additionalContext: context, scope: promptCacheScope)
            {
                return tokens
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
        if gemma4NativeMode == .on, let state = gemma4NativeState, !state.isDisabled,
            Gemma4NativeChatEncoding.applies(modelType: modelType, enabled: true),
            let template = Gemma4NativeChatEncoder.template(for: chatTemplate),
            let rendered = try? Gemma4NativeChatEncoder.render(
                messages: messages, tools: tools, additionalContext: additionalContext,
                bosToken: gemma4BosToken, template: template)
        {
            return upstream.encode(text: rendered, addSpecialTokens: false)
        }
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
