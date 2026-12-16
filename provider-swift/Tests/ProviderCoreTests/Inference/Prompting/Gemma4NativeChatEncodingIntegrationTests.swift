// Copyright © 2026 Eigen Labs.
//
// CPU-only integration/token-array oracle for `Gemma4NativeChatEncoding`:
// a synthetic Gemma-tokenizer directory carrying the served Gemma 4 chat
// template (sha256 94899c0f…) is loaded through the production
// `LocalTokenizerLoader` with `DARKBLOOM_GEMMA4_NATIVE_ENCODER` unset/off,
// `shadow` and `on`; every mode must produce the identical token ID array.
// The same directory with a modified template (unrecognized hash) must stay on
// the template route, and a shape the native renderer declines must fall back
// to swift-jinja with identical tokens.

import Crypto
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

@Suite("Gemma4 native chat encoding integration")
struct Gemma4NativeChatEncodingIntegrationTests {
    private static let flagKey = "DARKBLOOM_GEMMA4_NATIVE_ENCODER"
    private static let templateSHA256 =
        "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
    private static let nonQATTemplatesHA256 =
        "85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98"

    private static var templateURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Gemma4/chat_template.jinja")
    }

    private static var nonQATTemplateURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Gemma4/chat_template_nonqat.jinja")
    }

    private static func tokenizerDirectory(template: String? = nil) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemma4-native-chat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var vocabulary: [String: Int] = ["<unk>": 0, "<bos>": 1, "<eos>": 2]
        for value in 32...126 { vocabulary[String(UnicodeScalar(value)!)] = vocabulary.count }
        let added: [[String: Any]] = [
            ["id": 0, "content": "<unk>", "special": true],
            ["id": 1, "content": "<bos>", "special": true],
            ["id": 2, "content": "<eos>", "special": true],
        ]
        let config: [String: Any] = [
            "tokenizer_class": "GemmaTokenizer", "processor_class": "Gemma4Processor",
            "unk_token": "<unk>", "bos_token": "<bos>", "eos_token": "<eos>",
            "clean_up_tokenization_spaces": false,
        ]
        let data: [String: Any] = [
            "model": ["type": "BPE", "vocab": vocabulary, "merges": [String](), "unk_token": "<unk>"],
            "added_tokens": added,
            "decoder": ["type": "Fuse"],
        ]
        let modelConfig: [String: Any] = ["model_type": "gemma4", "architectures": ["Gemma4ForConditionalGeneration"]]
        let templateSource = try template ?? String(contentsOf: Self.templateURL, encoding: .utf8)
        if template == nil {
            let digest = SHA256.hash(data: Data(templateSource.utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(digest == Self.templateSHA256)
        }
        try JSONSerialization.data(withJSONObject: config).write(
            to: directory.appendingPathComponent("tokenizer_config.json"))
        try JSONSerialization.data(withJSONObject: data).write(
            to: directory.appendingPathComponent("tokenizer.json"))
        try JSONSerialization.data(withJSONObject: modelConfig).write(
            to: directory.appendingPathComponent("config.json"))
        try Data(templateSource.utf8).write(to: directory.appendingPathComponent("chat_template.jinja"))
        return directory
    }

    private static func environment(_ value: String) -> [String: String] {
        [flagKey: value, "DARKBLOOM_TTFT_PROMPT_CACHE": "0"]
    }

    private static let fixContext = ChatTemplateFixContext(modelType: "gemma4")

    /// The production chokepoint normalizes/sanitizes messages and tools
    /// (`ChatTemplateFixes.normalizeMessages` / `normalizeTools`) before the
    /// tokenizer bridge; raw `NSNull` would make swift-jinja throw in `off`
    /// mode. Exercise the bridge with those production types.
    private static func normalized(
        _ prompt: (id: String, messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, context: [String: any Sendable]?)
    ) throws -> (messages: [[String: any Sendable]], tools: [[String: any Sendable]]?) {
        (
            try ChatTemplateFixes.normalizeMessages(prompt.messages, context: fixContext),
            ChatTemplateFixes.normalizeTools(prompt.tools, context: fixContext)
        )
    }

    private static func normalizedMessages(
        _ messages: [[String: any Sendable]], tools: [[String: any Sendable]]? = nil
    ) throws -> (messages: [[String: any Sendable]], tools: [[String: any Sendable]]?) {
        (
            try ChatTemplateFixes.normalizeMessages(messages, context: fixContext),
            ChatTemplateFixes.normalizeTools(tools, context: fixContext)
        )
    }

    private static func prompts() -> [(id: String, messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, context: [String: any Sendable]?)] {
        let tool: [String: any Sendable] = [
            "type": "function",
            "function": [
                "name": "lookup",
                "description": "Look a value up with \"quotes\" and ünicode.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "key": [
                            "type": "string", "description": "Key.",
                            "enum": ["alpha", "béta"],
                        ] as [String: any Sendable],
                        "limit": ["type": "integer"] as [String: any Sendable],
                    ] as [String: any Sendable],
                    "required": ["key"],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ]
        return [
            (
                "simple-chat",
                [
                    ["role": "system", "content": "You are a helpful assistant."],
                    ["role": "user", "content": "What is the capital of France?"],
                    ["role": "assistant", "content": "Paris."],
                    ["role": "user", "content": "And of Japan?"],
                ], nil, ["enable_thinking": false]
            ),
            (
                "tool-round-trip",
                [
                    ["role": "user", "content": "Find alpha."],
                    ["role": "assistant", "content": NSNull(), "tool_calls": [[
                        "id": "call_1", "type": "function",
                        "function": [
                            "name": "lookup",
                            "arguments": [
                                "key": "alpha", "limit": 3,
                                "nested": ["b": true, "a": [1, 2] as [any Sendable]] as [String: any Sendable],
                            ] as [String: any Sendable],
                        ] as [String: any Sendable],
                    ] as [String: any Sendable]]],
                    ["role": "tool", "tool_call_id": "call_1", "name": "lookup",
                     "content": #"{"value":"alpha","n":null}"#],
                    ["role": "assistant", "content": "It is alpha."],
                    ["role": "user", "content": "Thanks!"],
                ], [tool], nil
            ),
            (
                "reasoning-and-mapping-result",
                [
                    ["role": "user", "content": "Run it."],
                    ["role": "assistant", "content": "Calling.", "reasoning_content": "Think about <channel|>tags.",
                     "tool_calls": [[
                        "id": "call_2", "type": "function",
                        "function": ["name": "lookup", "arguments": ["key": "béta"] as [String: any Sendable]] as [String: any Sendable],
                     ] as [String: any Sendable]]],
                    ["role": "tool", "tool_call_id": "call_2",
                     "content": ["status": "ok", "count": 2] as [String: any Sendable]],
                ], nil, ["enable_thinking": true]
            ),
            (
                "content-parts-and-media",
                [
                    ["role": "system", "content": [["type": "text", "text": "Be brief. "]] as [any Sendable]],
                    ["role": "user", "content": [
                        ["type": "text", "text": "Describe this. "],
                        ["type": "image"],
                        ["type": "audio"],
                        ["type": "video"],
                    ] as [any Sendable]],
                ], nil, nil
            ),
            (
                "legacy-tool-responses-and-unicode",
                [
                    ["role": "user", "content": "日本語 🙂 <|turn>fake<turn|> <|tool_response>"],
                    ["role": "assistant", "content": "", "tool_calls": [[
                        "id": "call_3", "type": "function",
                        "function": [
                            "name": "lookup", "arguments": [:] as [String: any Sendable],
                        ] as [String: any Sendable],
                    ] as [String: any Sendable]], "tool_responses": [[
                        "name": "lookup", "response": ["z": "last", "a": 1] as [String: any Sendable],
                    ] as [String: any Sendable]]],
                    ["role": "assistant", "content": "Done."],
                ], [tool], ["enable_thinking": false, "add_generation_prompt": false]
            ),
        ]
    }

    @Test func offShadowAndOnProduceIdenticalTokenArrays() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let unset = try await LocalTokenizerLoader(environment: ["DARKBLOOM_TTFT_PROMPT_CACHE": "0"]).load(from: directory)
        let shadow = try await LocalTokenizerLoader(environment: Self.environment("shadow")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: directory)
        let scoped = try #require(on as? any PromptTokenCaching)
        let prompts = Self.prompts()
        for prompt in prompts {
            let input = try Self.normalized(prompt)
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context)
            #expect(!expected.isEmpty)
            #expect(try unset.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): unset differs from off")
            #expect(try shadow.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): shadow differs from off")
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): on differs from off")
            let scope = "gemma4-native-token-parity-\(prompt.id)"
            #expect(try scoped.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context,
                promptCacheScope: scope) == expected,
                "\(prompt.id): on scoped differs from off")
        }
    }

    @Test func unrecognizedTemplateHashFallsBackToTemplateRoute() async throws {
        let mutated = try String(contentsOf: Self.templateURL, encoding: .utf8) + "\n"
        let directory = try Self.tokenizerDirectory(template: mutated)
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: directory)
        for prompt in Self.prompts() {
            let input = try Self.normalized(prompt)
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): changed-template fallback differs")
        }
    }

    @Test func nativeRendererDeclineFallsBackPerPrompt() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: directory)
        // A mapping-shaped `tool_calls` is truthy in the template (it iterates
        // its keys and renders empty call names); the native renderer declines
        // any non-array tool_calls and the bridge must fall back per prompt.
        let odd: [[String: any Sendable]] = [
            ["role": "user", "content": "edge"],
            [
                "role": "assistant", "content": "",
                "tool_calls": ["not": "an-array"] as [String: any Sendable],
            ],
        ]
        let input = try Self.normalizedMessages(odd)
        let expected = try off.applyChatTemplate(messages: input.messages, tools: input.tools, additionalContext: nil)
        #expect(try on.applyChatTemplate(messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
    }

    @Test func productionNSNumberToolArgumentsMatchAcrossModes() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: directory)
        // Production `decodeToolCallArguments` returns JSON numbers as NSNumber
        // (0/1/1.0 stay numbers, not booleans) and JSON booleans as Swift Bool.
        let rawArguments = #"{"limit":1,"offset":0,"ratio":0.5,"zeroF":0.0,"oneF":1.0,"truth":true,"false":false}"#
        let arguments = try #require(decodeToolCallArguments(rawArguments) as? [String: any Sendable])
        #expect(arguments["limit"] is NSNumber)
        #expect(arguments["offset"] is NSNumber)
        #expect(arguments["truth"] is Bool)
        let messages: [[String: any Sendable]] = [
            ["role": "user", "content": "Run with numbers."],
            [
                "role": "assistant", "content": "",
                "tool_calls": [[
                    "id": "call_numbers", "type": "function",
                    "function": [
                        "name": "lookup", "arguments": arguments,
                    ] as [String: any Sendable],
                ] as [String: any Sendable]] as [any Sendable],
            ],
            [
                "role": "tool", "tool_call_id": "call_numbers", "name": "lookup",
                "content": #"{"value":"ok"}"#,
            ],
        ]
        let input = try Self.normalizedMessages(messages)
        let expected = try off.applyChatTemplate(
            messages: input.messages, tools: input.tools, additionalContext: nil)
        let actual = try on.applyChatTemplate(
            messages: input.messages, tools: input.tools, additionalContext: nil)
        #expect(actual == expected, "NSNumber tool arguments must render identically in off/on")
    }

    @Test func promptTokenCacheScopedNativePathMatchesTemplate() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cachedEnvironment: (String) -> [String: String] = { mode in
            [
                Self.flagKey: mode,
                "DARKBLOOM_TTFT_PROMPT_CACHE": "1",
                "DARKBLOOM_TTFT_PROMPT_CACHE_VERIFY": "0",
            ]
        }
        let off = try await LocalTokenizerLoader(environment: cachedEnvironment("off")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: cachedEnvironment("on")).load(from: directory)
        let scoped = try #require(on as? any PromptTokenCaching)
        #expect(scoped.promptTokenCache?.isActive == true)
        for prompt in Self.prompts() {
            let input = try Self.normalized(prompt)
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context)
            let scope = "gemma4-native-cache-\(prompt.id)"
            let first = try scoped.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context,
                promptCacheScope: scope)
            let second = try scoped.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context,
                promptCacheScope: scope)
            #expect(first == expected, "\(prompt.id): cached native path differs from off")
            #expect(second == expected, "\(prompt.id): cached native repeat differs from off")
        }
    }

    @Test func contractIdentityStaysSharedAcrossModesAndTemplates() async throws {
        let pinnedDirectory = try Self.tokenizerDirectory()
        let mutatedDirectory = try Self.tokenizerDirectory(
            template: try String(contentsOf: Self.templateURL, encoding: .utf8) + "\n")
        defer {
            try? FileManager.default.removeItem(at: pinnedDirectory)
            try? FileManager.default.removeItem(at: mutatedDirectory)
        }
        let on = [Self.flagKey: "on"]
        let pinnedOff = try PromptContractIdentity.compute(modelDirectory: pinnedDirectory, environment: [:])
        let pinnedOn = try PromptContractIdentity.compute(modelDirectory: pinnedDirectory, environment: on)
        #expect(pinnedOn == pinnedOff, "native on must keep the shared template contract identity")
        let mutatedOff = try PromptContractIdentity.compute(modelDirectory: mutatedDirectory, environment: [:])
        let mutatedOn = try PromptContractIdentity.compute(modelDirectory: mutatedDirectory, environment: on)
        #expect(mutatedOn == mutatedOff, "mutated template keeps the shared renderer")
        for type in ["gemma4", "gemma4_text"] {
            for environment in [[:], [Self.flagKey: "off"], [Self.flagKey: "shadow"], [Self.flagKey: "on"]] {
                #expect(PromptContractIdentity.renderer(modelType: type, environment: environment)
                    == PromptContractIdentity.rendererVersion)
            }
        }
    }

    @Test func selfCheckFailureDisablesNativeServingAndKeepsTemplateTokens() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let selfChecks = Counter()
        let hooks = Gemma4NativeOracleHooks(selfCheck: { _, _, _ in
            selfChecks.increment()
            return false
        })
        let on = try await LocalTokenizerLoader(
            environment: Self.environment("on"), gemma4OracleHooks: hooks).load(from: directory)
        #expect(selfChecks.count == 1, "load-time self-check runs once for eligible on mode")
        for prompt in Self.prompts() {
            let input = try Self.normalized(prompt)
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): self-check failure must fall back to swift-jinja")
        }
        let pinnedOff = try PromptContractIdentity.compute(modelDirectory: directory, environment: [:])
        let pinnedOn = try PromptContractIdentity.compute(
            modelDirectory: directory, environment: [Self.flagKey: "on"])
        #expect(pinnedOn == pinnedOff, "self-check failure cannot change the contract renderer")
    }

    @Test func runtimeVerificationMismatchFallsBackAndDisablesNative() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let references = Counter()
        let hooks = Gemma4NativeOracleHooks(reference: { _, _, _, _, _ in
            references.increment()
            return .success([999_999])
        })
        let on = try await LocalTokenizerLoader(
            environment: Self.environment("on"), gemma4OracleHooks: hooks).load(from: directory)
        let prompts = Array(Self.prompts().prefix(2))
        for prompt in prompts {
            let input = try Self.normalized(prompt)
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): verification mismatch must fall back to swift-jinja")
        }
        #expect(references.count == 1, "mismatch disables native for later prompts")
    }

    /// Prompts valid under both served templates: the non-qat template trims a
    /// string system content only (`message['content'] | trim`), so the
    /// sequence-content system prompt of `content-parts-and-media` is replaced
    /// with its string-system variant.
    private static func nonQATPrompts() -> [(id: String, messages: [[String: any Sendable]], tools: [[String: any Sendable]]?, context: [String: any Sendable]?)] {
        var prompts = prompts().filter { $0.id != "content-parts-and-media" }
        prompts.append((
            "content-parts-media",
            [
                ["role": "system", "content": "Be brief."],
                ["role": "user", "content": [
                    ["type": "text", "text": "Describe this. "],
                    ["type": "image"],
                    ["type": "audio"],
                    ["type": "video"],
                ] as [any Sendable]],
            ], nil, nil
        ))
        return prompts
    }

    @Test func nonQATTemplateOffShadowOnProduceIdenticalTokenArraysAndContractIdentity() async throws {
        let source = try String(contentsOf: Self.nonQATTemplateURL, encoding: .utf8)
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == Self.nonQATTemplatesHA256)
        #expect(Gemma4NativeChatEncoder.template(for: source) == .nonQAT)
        #expect(Gemma4NativeChatEncoder.supportsTemplate(source))
        #expect(Gemma4NativeChatEncoder.supportsTemplate(
            try String(contentsOf: Self.templateURL, encoding: .utf8)))
        #expect(Gemma4NativeChatEncoder.template(for: source + "\n") == nil)
        #expect(Gemma4NativeChatEncoder.supportedTemplateSHA256s == Set([
            Self.templateSHA256, Self.nonQATTemplatesHA256,
        ]))
        let directory = try Self.tokenizerDirectory(template: source)
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
        let unset = try await LocalTokenizerLoader(
            environment: ["DARKBLOOM_TTFT_PROMPT_CACHE": "0"]).load(from: directory)
        let shadow = try await LocalTokenizerLoader(environment: Self.environment("shadow")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: directory)
        let scoped = try #require(on as? any PromptTokenCaching)
        for prompt in Self.nonQATPrompts() {
            let input = try Self.normalized(prompt)
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context)
            #expect(!expected.isEmpty)
            #expect(try unset.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): non-qat unset differs from off")
            #expect(try shadow.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): non-qat shadow differs from off")
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context) == expected,
                "\(prompt.id): non-qat on differs from off")
            #expect(try scoped.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: prompt.context,
                promptCacheScope: "gemma4-native-nonqat-\(prompt.id)") == expected,
                "\(prompt.id): non-qat on scoped differs from off")
        }
        // The native render is byte-identical with the same token IDs, so every
        // mode and both served templates keep the shared contract renderer.
        let onEnvironment = [Self.flagKey: "on"]
        let offContract = try PromptContractIdentity.compute(modelDirectory: directory, environment: [:])
        let shadowContract = try PromptContractIdentity.compute(
            modelDirectory: directory, environment: [Self.flagKey: "shadow"])
        let offFlagContract = try PromptContractIdentity.compute(
            modelDirectory: directory, environment: [Self.flagKey: "off"])
        let onContract = try PromptContractIdentity.compute(modelDirectory: directory, environment: onEnvironment)
        #expect(onContract == offContract, "non-qat template under on keeps the shared contract identity")
        #expect(shadowContract == offContract)
        #expect(offFlagContract == offContract)
        for type in ["gemma4", "gemma4_text", "gemma4_vision"] {
            for environment in [[:], [Self.flagKey: "off"], [Self.flagKey: "shadow"], onEnvironment] {
                #expect(PromptContractIdentity.renderer(modelType: type, environment: environment)
                    == PromptContractIdentity.rendererVersion, "\(type)")
            }
        }
    }

    @Test func explicitTemplateOverloadSelectsThePassedTemplateVariant() async throws {
        let qatSource = try String(contentsOf: Self.templateURL, encoding: .utf8)
        let nonQATSource = try String(contentsOf: Self.nonQATTemplateURL, encoding: .utf8)
        let qatDirectory = try Self.tokenizerDirectory()
        let nonQATDirectory = try Self.tokenizerDirectory(template: nonQATSource)
        defer {
            try? FileManager.default.removeItem(at: qatDirectory)
            try? FileManager.default.removeItem(at: nonQATDirectory)
        }
        let offQAT = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: qatDirectory)
        let onQAT = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: qatDirectory)
        let offNonQAT = try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: nonQATDirectory)
        let onNonQAT = try await LocalTokenizerLoader(environment: Self.environment("on")).load(from: nonQATDirectory)
        for prompt in Self.nonQATPrompts() {
            let input = try Self.normalized(prompt)
            let expectedQAT = try offQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: qatSource, tools: input.tools,
                additionalContext: prompt.context)
            let expectedNonQAT = try offNonQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: nonQATSource, tools: input.tools,
                additionalContext: prompt.context)
            #expect(try onQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: qatSource, tools: input.tools,
                additionalContext: prompt.context) == expectedQAT,
                "\(prompt.id): on qat explicit template differs")
            #expect(try onQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: nonQATSource, tools: input.tools,
                additionalContext: prompt.context) == expectedNonQAT,
                "\(prompt.id): on explicit non-qat template differs")
            #expect(try onNonQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: qatSource, tools: input.tools,
                additionalContext: prompt.context) == expectedQAT,
                "\(prompt.id): on tokenizer with non-qat fixture differs for qat explicit template")
            #expect(try onNonQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: nonQATSource, tools: input.tools,
                additionalContext: prompt.context) == expectedNonQAT,
                "\(prompt.id): on non-qat explicit template differs")
            // An unsupported explicit template keeps the swift-jinja template route.
            let unsupported = nonQATSource + "\n"
            let expectedUnsupported = try offQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: unsupported, tools: input.tools,
                additionalContext: prompt.context)
            #expect(try onQAT.applyChatTemplate(
                messages: input.messages, chatTemplate: unsupported, tools: input.tools,
                additionalContext: prompt.context) == expectedUnsupported,
                "\(prompt.id): unsupported explicit template differs")
        }
    }

    @Test func nativeStateSamplingAndDisable() {
        let zero = Gemma4NativeChatState(
            mode: .on, bosToken: "<bos>", verificationInterval: 0)
        for _ in 0..<6 {
            #expect(!zero.recordServed().sample, "VERIFY=0 disables sampled checks including the first four")
        }
        let interval = Gemma4NativeChatState(
            mode: .on, bosToken: "<bos>", verificationInterval: 3)
        #expect(interval.recordServed().sample)
        #expect(interval.recordServed().sample)
        #expect(interval.recordServed().sample)
        #expect(!interval.recordServed().sample)
        #expect(!interval.recordServed().sample)
        #expect(interval.recordServed().sample)
        interval.disable()
        #expect(interval.isDisabled)
        #expect(!interval.recordServed().sample)
    }
}


private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
