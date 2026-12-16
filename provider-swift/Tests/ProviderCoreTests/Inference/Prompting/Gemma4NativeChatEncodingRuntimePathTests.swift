// Copyright © 2026 Eigen Labs.
//
// CPU-only runtime-path tests for `Gemma4NativeChatEncoding`'s injectable
// hooks (`Gemma4NativeOracleHooks`): load-time self-check failure, synchronous
// first-four verification mismatch, shadow mismatch, background sampled
// verification mismatch, `VERIFY=0`, and off/unknown modes never touching the
// hooks. Each test uses the synthetic Gemma tokenizer directory carrying the
// served qat template (sha256 94899c0f…) and compares tokens against the
// unchanged `off` route.

import Crypto
import Foundation
import MLXLMCommon
import Testing
import Tokenizers

@testable import ProviderCore

@Suite("Gemma4 native chat encoding runtime paths")
struct Gemma4NativeChatEncodingRuntimePathTests {
    private static let flagKey = "DARKBLOOM_GEMMA4_NATIVE_ENCODER"
    private static let verifyKey = "DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY"
    private static let templateSHA256 =
        "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
    private static let fixContext = ChatTemplateFixContext(modelType: "gemma4")

    private static var templateURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Gemma4/chat_template.jinja")
    }

    private static func tokenizerDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemma4-native-chat-runtime-\(UUID().uuidString)", isDirectory: true)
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
        let modelConfig: [String: Any] = [
            "model_type": "gemma4", "architectures": ["Gemma4ForConditionalGeneration"],
        ]
        let templateSource = try String(contentsOf: Self.templateURL, encoding: .utf8)
        let digest = SHA256.hash(data: Data(templateSource.utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(digest == Self.templateSHA256)
        try JSONSerialization.data(withJSONObject: config).write(
            to: directory.appendingPathComponent("tokenizer_config.json"))
        try JSONSerialization.data(withJSONObject: data).write(
            to: directory.appendingPathComponent("tokenizer.json"))
        try JSONSerialization.data(withJSONObject: modelConfig).write(
            to: directory.appendingPathComponent("config.json"))
        try Data(templateSource.utf8).write(to: directory.appendingPathComponent("chat_template.jinja"))
        return directory
    }

    private static func environment(_ mode: String, verify: String = "256") -> [String: String] {
        [
            flagKey: mode, verifyKey: verify,
            "DARKBLOOM_TTFT_PROMPT_CACHE": "0",
        ]
    }

    private static func prompt(
        _ text: String
    ) throws -> (messages: [[String: any Sendable]], tools: [[String: any Sendable]]?) {
        let messages: [[String: any Sendable]] = [
            ["role": "system", "content": "You are a helpful assistant."],
            ["role": "user", "content": text],
        ]
        return (
            messages: try ChatTemplateFixes.normalizeMessages(messages, context: fixContext),
            tools: nil
        )
    }

    private static func baselineOff(
        _ directory: URL
    ) async throws -> any MLXLMCommon.Tokenizer {
        try await LocalTokenizerLoader(environment: Self.environment("off")).load(from: directory)
    }

    private static func waitUntil(
        timeout: TimeInterval = 5, _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    @Test func loadTimeSelfCheckFailureFallsBackToSwiftJinja() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await Self.baselineOff(directory)
        let recorder = HookRecorder()
        recorder.setSelfCheck { _, _, _ in false }
        let on = try await LocalTokenizerLoader(
            environment: Self.environment("on", verify: "1"), gemma4OracleHooks: recorder.hooks()
        ).load(from: directory)
        let scoped = try #require(on as? any PromptTokenCaching)
        #expect(recorder.selfCheckCalls == 1)
        for index in 0..<5 {
            let input = try Self.prompt("Self-check fallback \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
            #expect(try scoped.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil,
                promptCacheScope: "selfcheck-\(index)") == expected)
        }
        #expect(recorder.referenceCalls == 0, "disabled state must skip native serving and sampled verification")
        #expect(recorder.nativeTokensCalls == 0)
        #expect(recorder.disableCalls == 0, "load-time self-check failure starts disabled without a runtime disable")
        // Prompt contract identity stays the shared template renderer in every
        // mode; a loader self-check cannot change it.
    }

    @Test func synchronousFirstFourMismatchFallsBackAndDisablesRoute() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await Self.baselineOff(directory)
        let recorder = HookRecorder()
        recorder.setReference { _, _, _, _, _ in .success([10_000, 10_001]) }
        let on = try await LocalTokenizerLoader(
            environment: Self.environment("on", verify: "1"), gemma4OracleHooks: recorder.hooks()
        ).load(from: directory)
        let first = try Self.prompt("First prompt")
        let expected = try off.applyChatTemplate(
            messages: first.messages, tools: first.tools, additionalContext: nil)
        let served = try on.applyChatTemplate(
            messages: first.messages, tools: first.tools, additionalContext: nil)
        #expect(served == expected, "a first-four mismatch must fall back to swift-jinja tokens")
        #expect(recorder.referenceCalls == 1)
        #expect(recorder.disableCalls == 1)
        for index in 0..<5 {
            let input = try Self.prompt("Later \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
        }
        #expect(recorder.referenceCalls == 1, "disabled state must skip further synchronous verification")
        #expect(recorder.nativeTokensCalls == 0)
        #expect(recorder.selfCheckCalls == 1)
    }

    @Test func shadowMismatchDisablesAndStopsComparisons() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await Self.baselineOff(directory)
        let recorder = HookRecorder()
        recorder.setNativeTokens { _, _, _, _, _, _ in [10_000] }
        let shadow = try await LocalTokenizerLoader(
            environment: Self.environment("shadow", verify: "1"), gemma4OracleHooks: recorder.hooks()
        ).load(from: directory)
        let first = try Self.prompt("Shadow first")
        let expected = try off.applyChatTemplate(
            messages: first.messages, tools: first.tools, additionalContext: nil)
        #expect(try shadow.applyChatTemplate(
            messages: first.messages, tools: first.tools, additionalContext: nil) == expected)
        let sawShadowCall = await Self.waitUntil { recorder.nativeTokensCalls >= 1 }
        #expect(sawShadowCall)
        let sawDisable = await Self.waitUntil { recorder.disableCalls == 1 }
        #expect(sawDisable, "background shadow comparison must disable the state after a mismatch")
        #expect(recorder.nativeTokensCalls == 1)
        #expect(recorder.referenceCalls == 0, "shadow mode compares off-path, never through the synchronous reference")
        for index in 0..<3 {
            let input = try Self.prompt("Shadow later \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try shadow.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
        }
        #expect(recorder.nativeTokensCalls == 1, "shadow mismatch must stop further comparisons")
        #expect(recorder.disableCalls == 1)
        #expect(recorder.selfCheckCalls == 1)
    }

    @Test func backgroundSampledVerificationMismatchDisablesRoute() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await Self.baselineOff(directory)
        let recorder = HookRecorder()
        recorder.setReference { messages, tools, additionalContext, _, upstream in
            if recorder.referenceCalls >= 5 {
                return .success([10_000])
            }
            return Result {
                let rendered = try Gemma4NativeChatEncoder.render(
                    messages: messages, tools: tools, additionalContext: additionalContext,
                    bosToken: "<bos>")
                return upstream.encode(text: rendered, addSpecialTokens: false)
            }
        }
        let on = try await LocalTokenizerLoader(
            environment: Self.environment("on", verify: "1"), gemma4OracleHooks: recorder.hooks()
        ).load(from: directory)
        for index in 0..<4 {
            let input = try Self.prompt("Sync verify \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
            #expect(recorder.referenceCalls == index + 1)
        }
        let fifth = try Self.prompt("Background verify 5")
        let expectedFifth = try off.applyChatTemplate(
            messages: fifth.messages, tools: fifth.tools, additionalContext: nil)
        #expect(try on.applyChatTemplate(
            messages: fifth.messages, tools: fifth.tools, additionalContext: nil) == expectedFifth)
        let sawBackgroundCall = await Self.waitUntil { recorder.referenceCalls >= 5 }
        #expect(sawBackgroundCall)
        let sawDisable = await Self.waitUntil { recorder.disableCalls == 1 }
        #expect(sawDisable, "background verification must disable the route after a mismatch")
        for index in 5..<8 {
            let input = try Self.prompt("After background disable \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
        }
        #expect(recorder.referenceCalls == 5, "background mismatch must disable the native route")
        #expect(recorder.disableCalls == 1)
        #expect(recorder.nativeTokensCalls == 0)
        #expect(recorder.selfCheckCalls == 1)
    }

    @Test func verifyZeroSkipsAllSampledChecksIncludingFirstFour() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await Self.baselineOff(directory)
        let onRecorder = HookRecorder()
        let on = try await LocalTokenizerLoader(
            environment: Self.environment("on", verify: "0"), gemma4OracleHooks: onRecorder.hooks()
        ).load(from: directory)
        let scoped = try #require(on as? any PromptTokenCaching)
        for index in 0..<6 {
            let input = try Self.prompt("Verify zero \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try on.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
        }
        for index in 0..<2 {
            let input = try Self.prompt("Verify zero scoped \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try scoped.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil,
                promptCacheScope: "verify-zero-\(index)") == expected)
        }
        #expect(onRecorder.selfCheckCalls == 1)
        #expect(onRecorder.referenceCalls == 0)
        #expect(onRecorder.nativeTokensCalls == 0)

        let shadowRecorder = HookRecorder()
        let shadow = try await LocalTokenizerLoader(
            environment: Self.environment("shadow", verify: "0"), gemma4OracleHooks: shadowRecorder.hooks()
        ).load(from: directory)
        for index in 0..<3 {
            let input = try Self.prompt("Shadow verify zero \(index)")
            let expected = try off.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil)
            #expect(try shadow.applyChatTemplate(
                messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
        }
        #expect(shadowRecorder.selfCheckCalls == 1)
        #expect(shadowRecorder.referenceCalls == 0)
        #expect(shadowRecorder.nativeTokensCalls == 0)
    }

    @Test func offAndUnknownModesNeverInvokeHooks() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await Self.baselineOff(directory)
        for mode in ["off", "0", "false", "enabled", "bogus", "", " "] {
            let recorder = HookRecorder()
            let tokenizer = try await LocalTokenizerLoader(
                environment: Self.environment(mode, verify: "1"), gemma4OracleHooks: recorder.hooks()
            ).load(from: directory)
            let scoped = try #require(tokenizer as? any PromptTokenCaching)
            #expect(recorder.selfCheckCalls == 0, "\(mode)")
            for index in 0..<3 {
                let input = try Self.prompt("Off mode \(mode) \(index)")
                let expected = try off.applyChatTemplate(
                    messages: input.messages, tools: input.tools, additionalContext: nil)
                #expect(try tokenizer.applyChatTemplate(
                    messages: input.messages, tools: input.tools, additionalContext: nil) == expected)
                #expect(try scoped.applyChatTemplate(
                    messages: input.messages, tools: input.tools, additionalContext: nil,
                    promptCacheScope: "off-\(mode)-\(index)") == expected)
            }
            #expect(recorder.selfCheckCalls == 0, "\(mode): self-check must not run")
            #expect(recorder.referenceCalls == 0, "\(mode): reference must not run")
            #expect(recorder.nativeTokensCalls == 0, "\(mode): native tokens must not run")
            #expect(recorder.disableCalls == 0, "\(mode): disable callback must not run")
        }
    }
}

/// Thread-safe counters/overrides for the injectable runtime hooks.
private final class HookRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _selfCheckCalls = 0
    private var _nativeTokensCalls = 0
    private var _referenceCalls = 0
    private var _disableCalls = 0
    private var _selfCheck: @Sendable (any Tokenizers.Tokenizer, String, String?) -> Bool = { _, _, _ in true }
    private var _nativeTokens: Gemma4NativeOracleHooks.NativeTokens?
    private var _reference: Gemma4NativeOracleHooks.Reference?

    var selfCheckCalls: Int { lock.withLock { _selfCheckCalls } }
    var nativeTokensCalls: Int { lock.withLock { _nativeTokensCalls } }
    var referenceCalls: Int { lock.withLock { _referenceCalls } }
    var disableCalls: Int { lock.withLock { _disableCalls } }

    func setSelfCheck(_ implementation: @escaping @Sendable (any Tokenizers.Tokenizer, String, String?) -> Bool) {
        lock.withLock { _selfCheck = implementation }
    }

    func setNativeTokens(_ implementation: @escaping Gemma4NativeOracleHooks.NativeTokens) {
        lock.withLock { _nativeTokens = implementation }
    }

    func setReference(_ implementation: @escaping Gemma4NativeOracleHooks.Reference) {
        lock.withLock { _reference = implementation }
    }

    func hooks() -> Gemma4NativeOracleHooks {
        Gemma4NativeOracleHooks(
            selfCheck: { [self] upstream, template, bosToken in
                let implementation = lock.withLock {
                    () -> @Sendable (any Tokenizers.Tokenizer, String, String?) -> Bool in
                    _selfCheckCalls += 1
                    return _selfCheck
                }
                return implementation(upstream, template, bosToken)
            },
            reference: { [self] messages, tools, additionalContext, template, upstream in
                let implementation = lock.withLock {
                    () -> Gemma4NativeOracleHooks.Reference? in
                    _referenceCalls += 1
                    return _reference
                }
                if let implementation {
                    return implementation(messages, tools, additionalContext, template, upstream)
                }
                return Result {
                    try upstream.applyChatTemplate(
                        messages: messages, chatTemplate: .literal(template),
                        addGenerationPrompt: true, truncation: false, maxLength: nil,
                        tools: tools, additionalContext: additionalContext)
                }
            },
            nativeTokens: { [self] messages, tools, additionalContext, bosToken, servedTemplate, upstream in
                let implementation = lock.withLock {
                    () -> Gemma4NativeOracleHooks.NativeTokens? in
                    _nativeTokensCalls += 1
                    return _nativeTokens
                }
                if let implementation {
                    return implementation(
                        messages, tools, additionalContext, bosToken, servedTemplate, upstream)
                }
                guard let rendered = try? Gemma4NativeChatEncoder.render(
                    messages: messages, tools: tools, additionalContext: additionalContext,
                    bosToken: bosToken, template: servedTemplate)
                else { return nil }
                return upstream.encode(text: rendered, addSpecialTokens: false)
            },
            didDisable: { [self] in
                lock.withLock { _disableCalls += 1 }
            })
    }
}
