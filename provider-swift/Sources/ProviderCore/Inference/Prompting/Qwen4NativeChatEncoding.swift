// Copyright © 2026 Eigen Labs.
import Foundation
import Hub
import Jinja
import MLXLMCommon
import Tokenizers

/// Qwen4-35B-A3B prompts from the SDK's native encoder instead of the compat
/// `chat_template.jinja`: on by default; `DARKBLOOM_QWEN4_NATIVE_ENCODER=0`
/// (read once per process) restores the template route.
///
/// The model's own tokenizer (`encoding_qwen4.py`) renders a conversation as
/// segments and tokenizes each one alone: protocol scaffolding recognises
/// special tokens, message data never does. One template render tokenized once
/// merges across segment boundaries (about 30 % of tool conversations get other
/// IDs) and turns special-token text in messages into control tokens.
/// `Qwen4ChatEncoder` ports that encoder; here every prompt the bridge
/// tokenizes for a `qwen4_moe` model (text requests, media requests through the
/// SDK processor, counts) goes through it:
/// - messages, tools (`additionalContext["tools"]` as `TemplateJSONOrder` set
///   them, or the `tools` argument) and earlier calls' arguments keep the
///   request's member order (`json(_:)` reads ordered `Jinja.Value`s);
/// - `reasoning_effort`, `enable_thinking` and `preserve_thinking` come from the
///   same template context the template would read (`options(_:)`);
/// - scaffolding segments are tokenized by the served tokenizer, data segments
///   by a second instance of the same `tokenizer.json` without added tokens.
///
/// The encoder's text equals the reference in all 678 golden cases; its token
/// IDs are exact wherever the BPE is: swift-transformers 1.3.3 (the resolved
/// version) gets 568/672 golden cases, the rest being that library's own
/// `ignore_merges` and grapheme-split differences, which the template path has
/// too; 1.4.0's Tokenizers give 672/672. With the switch off the template
/// route renders every prompt, as before.
enum Qwen4NativeChatEncoding {
    static let environmentKey = PromptContractIdentity.qwen4NativeEncoderEnvironmentKey

    static let enabledInProcess = enabled(environment: ProcessInfo.processInfo.environment)

    /// The same reading as the prompt contract's (`PromptContractIdentity.renderer`).
    static func enabled(environment: [String: String]) -> Bool {
        PromptContractIdentity.qwen4NativeEncoderEnabled(environment: environment)
    }

    static func applies(modelType: String?, enabled: Bool = enabledInProcess) -> Bool {
        enabled && Qwen4CompatTokenizer.applies(modelType: modelType)
    }

    /// The data tokenizer's `tokenizer.json`: the served one without added
    /// tokens, so special-token text in data is encoded as ordinary bytes.
    /// `Config` resolves `addedTokens` before `added_tokens`, so both are cleared.
    static func dataTokenizerData(_ tokenizerData: Config) -> Config {
        guard var fields = tokenizerData.dictionary() else { return tokenizerData }
        for key: BinaryDistinctString in ["addedTokens", "added_tokens"] { fields[key] = Config([Config]()) }
        return Config(fields)
    }

    /// The segment tokenizer for a `qwen4_moe` bridge: `structure` is the served
    /// tokenizer; the data tokenizer is built from the same files.
    static func segmentTokenizer(
        structure: any Tokenizers.Tokenizer, tokenizerConfig: Config, tokenizerData: Config
    ) throws -> Qwen4DualSegmentTokenizer {
        let data = try PreTrainedTokenizer(
            tokenizerConfig: tokenizerConfig, tokenizerData: dataTokenizerData(tokenizerData))
        return Qwen4DualSegmentTokenizer(
            structure: { structure.encode(text: $0, addSpecialTokens: false) },
            data: { data.encode(text: $0, addSpecialTokens: false) })
    }

    /// A template value as the encoder's ordered JSON: `Jinja.Value` objects
    /// keep their member order; Swift dictionaries (no order) are sorted, as
    /// the template path sorts them.
    static func json(_ value: Any?) throws -> Qwen4ChatJSON {
        switch value {
        case let jinja as Jinja.Value:
            switch jinja {
            case .null, .undefined: return .null
            case .boolean(let flag): return .bool(flag)
            case .int(let number): return .integer(String(number))
            case .double(let number): return .double(number)
            case .string(let text): return .string(text)
            case .array(let items): return .array(try items.map { try json($0) })
            case .object(let members):
                return .object(try members.map { Qwen4ChatJSON.Member($0.key, try json($0.value)) })
            case .function, .macro:
                throw Qwen4ChatEncoderError.invalidInput("a callable is not a JSON value")
            }
        case let items as [any Sendable]:
            return .array(try items.map { try json($0) })
        case let items as [Any?]:
            return .array(try items.map { try json($0) })
        case let members as [String: any Sendable]:
            return .object(try members.keys.sorted().map { Qwen4ChatJSON.Member($0, try json(members[$0])) })
        default:
            return try Qwen4ChatJSON(any: value)
        }
    }

    /// The encoder options the template context carries.
    static func options(_ context: [String: any Sendable]?) -> Qwen4ChatEncoder.Options {
        func flag(_ key: String) -> Bool? {
            switch context?[key] {
            case let value as Bool: value
            case let value as Jinja.Value: if case .boolean(let b) = value { b } else { nil }
            default: nil
            }
        }
        let effort: String? =
            switch context?["reasoning_effort"] {
            case let value as String: value
            case let value as Jinja.Value: if case .string(let s) = value { s } else { nil }
            default: nil
            }
        return Qwen4ChatEncoder.Options(
            addGenerationPrompt: flag("add_generation_prompt") ?? true,
            enableThinking: flag("enable_thinking"), reasoningEffort: effort,
            preserveThinking: flag("preserve_thinking") ?? true)
    }

    /// The prompt's token IDs from the native encoder.
    static func tokens(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?, tokenizer: some Qwen4SegmentTokenizer
    ) throws -> [Int] {
        let encodedMessages = try messages.map { message in try json(message as [String: any Sendable]) }
        var encodedTools: [Qwen4ChatJSON]?
        if let tools {
            encodedTools = try tools.map { try json($0 as [String: any Sendable]) }
        } else if let declared = additionalContext?["tools"] {
            if case .array(let items) = try json(declared) { encodedTools = items }
        }
        // `json` sorts a Swift dictionary's members; a message's own keys carry
        // no order the encoder reads (it reads them by name).
        return try Qwen4ChatEncoder.encodeTokens(
            messages: encodedMessages, tools: encodedTools, options: options(additionalContext),
            tokenizer: tokenizer)
    }
}
