// Copyright © 2026 Eigen Labs.
import Foundation
import Hummingbird
import MLXLMServer
import Testing
@testable import ProviderCore

/// F23: `usage.completion_tokens_details.reasoning_tokens` is present on every
/// usage block, 0 when nothing was reasoned. F24: `reasoning.exclude: true` and
/// `include_reasoning: false` withhold the reasoning on every family, which is
/// still counted there.
@Suite struct ReasoningUsageConformanceTests {
    typealias Responder = LocalChatUploadResponder<RouterResponder<BasicRequestContext>>
    typealias Decoration = ClusterAPIDecorationTests

    static let usageFrame = Decoration.frame(["object": "chat.completion.chunk", "choices": [] as [Any],
        "usage": ["prompt_tokens": 3, "completion_tokens": 4, "total_tokens": 7]])

    static func reasoningTokens(_ frame: String) -> Int? {
        let usage = Decoration.payload(frame)?["usage"] as? [String: Any]
        return (usage?["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int
    }

    static func decorated(_ frames: [String], countTokens: (@Sendable (String) -> Int)?,
                          usage: EngineV2RequestUsageSignal? = nil) async throws -> [String] {
        let source = AsyncThrowingStream<String, Error> { continuation in
            for frame in frames { continuation.yield(frame) }
            continuation.finish()
        }
        var out: [String] = []
        for try await frame in Responder.decorating(source, countTokens: countTokens, usage: usage) { out.append(frame) }
        return out
    }

    static let words: @Sendable (String) -> Int = { $0.split(separator: " ").count }

    @Test func theCoordinatorSpliceWritesZero() {
        #expect(Self.reasoningTokens(ProviderLoop.injectReasoningTokens(into: Self.usageFrame, reasoningTokens: 0)) == 0)
        #expect(Self.reasoningTokens(ProviderLoop.injectReasoningTokens(into: Self.usageFrame, reasoningTokens: 37)) == 37)
        let both = ProviderLoop.injectCachedTokens(
            into: ProviderLoop.injectReasoningTokens(into: Self.usageFrame, reasoningTokens: 0), cachedTokens: 5)
        #expect(Self.reasoningTokens(both) == 0)
        // Cached tokens keep their rule: written only when some were cached.
        let uncached = ProviderLoop.injectCachedTokens(into: Self.usageFrame, cachedTokens: 0)
        #expect((Decoration.payload(uncached)?["usage"] as? [String: Any])?["prompt_tokens_details"] == nil)
    }

    /// The local API: 0 without reasoning, with or without a counter; the
    /// withheld reasoning counted with the reasoning sent.
    @Test func everyStreamedUsageBlockCarriesReasoningTokens() async throws {
        for counter in [Self.words, nil] as [(@Sendable (String) -> Int)?] {
            let out = try await Self.decorated([Self.usageFrame], countTokens: counter)
            #expect(Self.reasoningTokens(out[0]) == 0)
        }
        let thought = Decoration.frame(["object": "chat.completion.chunk",
            "choices": [["index": 0, "delta": ["reasoning_content": "one two"]]]])
        let signal = EngineV2RequestUsageSignal()
        signal.recordWithheldReasoning(" three")
        let out = try await Self.decorated([thought, Self.usageFrame], countTokens: Self.words, usage: signal)
        #expect(Self.reasoningTokens(out[1]) == 3)
        let withheldOnly = EngineV2RequestUsageSignal()
        withheldOnly.recordWithheldReasoning("a b c d e f")
        let excluded = try await Self.decorated([Self.usageFrame], countTokens: Self.words, usage: withheldOnly)
        #expect(Self.reasoningTokens(excluded[0]) == 4, "clamped to completion_tokens")
        // Reasoning that cannot be counted is not reported as zero.
        let uncounted = try await Self.decorated([thought, Self.usageFrame], countTokens: nil)
        #expect(Self.reasoningTokens(uncounted[1]) == nil)
    }

    @Test func aCollectedCompletionCarriesReasoningTokens() throws {
        func tokens(_ reasoning: String?, withheld: String = "", counter: (@Sendable (String) -> Int)?) throws -> Int? {
            let completion = OpenAIChatCompletionResponse(id: "chatcmpl-1", model: "m", choices: [
                .init(index: 0, message: .init(role: .assistant, content: .text("Hi"), reasoningContent: reasoning),
                      finishReason: "stop")], usage: .init(promptTokens: 3, completionTokens: 9))
            let signal = EngineV2RequestUsageSignal()
            signal.recordWithheldReasoning(withheld)
            let bytes = try #require(try Responder.decoratedJSON(completion, countTokens: counter, usage: signal))
            let object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let usage = object["usage"] as? [String: Any]
            return (usage?["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int
        }
        #expect(try tokens(nil, counter: Self.words) == 0)
        #expect(try tokens(nil, counter: nil) == 0)
        #expect(try tokens("one two", counter: Self.words) == 2)
        #expect(try tokens(nil, withheld: "one two three", counter: Self.words) == 3)
        #expect(try tokens("one", counter: nil) == nil)
    }

    @Test func localStreamedAndCollectedResponsesCarryCachedTokens() async throws {
        let hitSignal = EngineV2RequestUsageSignal()
        hitSignal.record(prefixCacheHitTokens: 2)
        let streamedHit = try await Self.decorated([Self.usageFrame], countTokens: Self.words, usage: hitSignal)
        let streamedUsage = Decoration.payload(streamedHit[0])?["usage"] as? [String: Any]
        #expect((streamedUsage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int == 2)

        // Clamped to prompt_tokens on overflow.
        let clampedSignal = EngineV2RequestUsageSignal()
        clampedSignal.record(prefixCacheHitTokens: 99)
        let streamedClamped = try await Self.decorated([Self.usageFrame], countTokens: Self.words, usage: clampedSignal)
        let clampedUsage = Decoration.payload(streamedClamped[0])?["usage"] as? [String: Any]
        #expect((clampedUsage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int == 3)

        // Zero hits omit prompt_tokens_details.
        let missSignal = EngineV2RequestUsageSignal()
        missSignal.record(prefixCacheHitTokens: 0)
        let streamedMiss = try await Self.decorated([Self.usageFrame], countTokens: Self.words, usage: missSignal)
        let missUsage = Decoration.payload(streamedMiss[0])?["usage"] as? [String: Any]
        #expect(missUsage?["prompt_tokens_details"] == nil)

        // Collected JSON path matches SSE behavior.
        let completion = OpenAIChatCompletionResponse(id: "chatcmpl-cache", model: "m", choices: [
            .init(index: 0, message: .init(role: .assistant, content: .text("Hi"), reasoningContent: nil),
                  finishReason: "stop")], usage: .init(promptTokens: 10, completionTokens: 4))
        let jsonSignal = EngineV2RequestUsageSignal()
        jsonSignal.record(prefixCacheHitTokens: 8)
        let hitBytes = try #require(try Responder.decoratedJSON(completion, countTokens: Self.words, usage: jsonSignal))
        let hitObj = try #require(try JSONSerialization.jsonObject(with: hitBytes) as? [String: Any])
        let hitUsage = hitObj["usage"] as? [String: Any]
        #expect((hitUsage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int == 8)

        let missBytes = try #require(try Responder.decoratedJSON(completion, countTokens: Self.words, usage: missSignal))
        let missObj = try #require(try JSONSerialization.jsonObject(with: missBytes) as? [String: Any])
        #expect((missObj["usage"] as? [String: Any])?["prompt_tokens_details"] == nil)

        // Zero prompt tokens clamps cached_tokens to 0 and omits prompt_tokens_details (matching SSE).
        let zeroPrompt = OpenAIChatCompletionResponse(id: "chatcmpl-zero", model: "m", choices: [
            .init(index: 0, message: .init(role: .assistant, content: .text("Hi"), reasoningContent: nil),
                  finishReason: "stop")], usage: .init(promptTokens: 0, completionTokens: 4))
        let zeroPromptBytes = try #require(try Responder.decoratedJSON(zeroPrompt, countTokens: Self.words, usage: jsonSignal))
        let zeroPromptObj = try #require(try JSONSerialization.jsonObject(with: zeroPromptBytes) as? [String: Any])
        #expect((zeroPromptObj["usage"] as? [String: Any])?["prompt_tokens_details"] == nil)
    }

    /// The decline withholds reasoning on the families that do not read it
    /// themselves; Flint, GLM-5.3 and Inkling 2 keep their own rules.
    @Test func aDeclineWithholdsTheReasoning() throws {
        func withholds(_ fields: String, modelType: String) throws -> Bool {
            let body = Data((#"{"model":"m","messages":[{"role":"user","content":"hi"}]"# + fields + "}").utf8)
            let request = try ProviderLoop.decodeOpenAIRequest(body)
            let controls = ProviderLoop.extractChatTemplateControls(from: body)
            return ProviderPromptContractPipeline.withholdsReasoning(request, controls: controls, modelType: modelType)
        }
        for type in ["qwen4_moe", "qwen3_5_moe", "qwen3_5", "nemotron_h", "mimo_v2", "diffusion_gemma"] {
            #expect(try withholds(#","reasoning":{"effort":"low","exclude":true}"#, modelType: type), "\(type)")
            #expect(try withholds(#","include_reasoning":false"#, modelType: type), "\(type)")
            #expect(!(try withholds(#","reasoning":{"effort":"low","exclude":false}"#, modelType: type)), "\(type)")
            #expect(!(try withholds(#","include_reasoning":true"#, modelType: type)), "\(type)")
            #expect(!(try withholds("", modelType: type)), "\(type)")
        }
        let controls = ProviderLoop.extractChatTemplateControls(
            from: Data(#"{"model":"m","messages":[],"include_reasoning":false}"#.utf8))
        // Flint, GLM-5.3 and Inkling 2 keep their own rules. GPT-OSS and
        // Gemma 4 reasoning is split by the SDK's Harmony and Gemma 4 parsers
        // after the router, so it is returned as before.
        for type in ["flint", "glm5_next", Inkling2ModelIdentity.modelType, "gpt_oss", "gemma4", "gemma3"] {
            #expect(!ProviderPromptContractPipeline.declinesReasoning(controls, modelType: type), "\(type)")
        }
    }

    /// `/v1/responses` reads the decline as chat does (`LocalResponseRequest`):
    /// its controls carried only the MiMo, GLM-5.3 and Flint captures.
    @Test func theResponsesRouteReadsTheDecline() throws {
        func declines(_ fields: String) throws -> Bool {
            try JSONDecoder().decode(LocalResponseRequest.self,
                from: Data((#"{"model":"m","input":"hi""# + fields + "}").utf8)).templateControls.declinesReasoning
        }
        #expect(try declines(#","reasoning":{"effort":"low","exclude":true}"#))
        #expect(try declines(#","include_reasoning":false"#))
        #expect(!(try declines(#","reasoning":{"effort":"low"}"#)))
        #expect(!(try declines(#","include_reasoning":true"#)))
        #expect(!(try declines("")))
    }

    @Test func theDeclineSwitchRestoresTheEarlierRule() {
        let key = ProviderPromptContractPipeline.declinedReasoningEnvironmentKey
        #expect(key == "DARKBLOOM_DECLINED_REASONING_WITHHOLD")
        #expect(ProviderPromptContractPipeline.declinedReasoningEnabled(in: [:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ProviderPromptContractPipeline.declinedReasoningEnabled(in: [key: off]), "\(off)")
        }
        let controls = ProviderLoop.extractChatTemplateControls(
            from: Data(#"{"model":"m","messages":[],"include_reasoning":false}"#.utf8))
        let off = ProviderPromptContractPipeline.$declinedReasoningOverride.withValue(false) {
            ProviderPromptContractPipeline.declinesReasoning(controls, modelType: "qwen3_5_moe")
        }
        #expect(!off)
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    /// The stream itself, through the production event stream and the SDK's
    /// OpenAI service with the `qwen3` think parser, as Qwen 3.6 is served
    /// without tools (the raw-text route): a declined thought is split on the
    /// native channel and withheld, and the answer is the same as when the
    /// thought is returned.
    @Test func aDeclinedThoughtIsWithheldFromTheStream() async throws {
        func serve(_ fields: String) async throws -> (reasoning: String, content: String) {
            let body = Data((#"{"model":"m","messages":[{"role":"user","content":"Hello"}]"# + fields + "}").utf8)
            var request = try ProviderLoop.decodeOpenAIRequest(body, modelType: "qwen3_5_moe")
            request.reasoningParser = .qwen3
            let withholds = ProviderPromptContractPipeline.withholdsReasoning(
                request, controls: ProviderLoop.extractChatTemplateControls(from: body), modelType: "qwen3_5_moe")
            let engine = DeclinedThoughtEngine(withholds: withholds,
                chunks: ["The user says hello.", " Keep it short.", "</think>\n\n", "Hello", " there."])
            var reasoning = ""
            var content = ""
            for try await frame in try await MLXOpenAIService(engine: engine).streamChatCompletionFrames(
                request: request) {
                guard let chunk = ProviderLoop.parseStreamChunk(frame) else { continue }
                reasoning += chunk.reasoningDelta ?? ""
                content += chunk.contentDelta ?? ""
            }
            return (reasoning, content)
        }
        let shown = try await serve("")
        #expect(shown.reasoning == "The user says hello. Keep it short.")
        #expect(shown.content.hasSuffix("Hello there."))
        for decline in [#","reasoning":{"effort":"low","exclude":true}"#, #","include_reasoning":false"#] {
            let withheld = try await serve(decline)
            #expect(withheld.reasoning.isEmpty, "\(decline)")
            #expect(withheld.content == shown.content, "\(decline)")
        }
    }
}

/// The production event stream on the raw-text route, as
/// `MultiModelBatchSchedulerEngine` builds it for Qwen 3.6 without tools: the
/// prompt's open thought seeds the downstream `<think>` parser.
private struct DeclinedThoughtEngine: MLXServerEngine {
    let withholds: Bool
    let chunks: [String]

    func availableModels() async throws -> [MLXServerModel] { [] }

    func streamChatCompletion(
        request: OpenAIChatCompletionRequest
    ) async throws -> AsyncThrowingStream<MLXServerGenerationEvent, Error> {
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for chunk in chunks { upstream.continuation.yield(.chunk(chunk)) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 9, tokensPerSecond: 0, finishReason: nil))
        upstream.continuation.finish()
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5_moe")
        return try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model),
            reasoningPrefix: ReasoningPromptProbe.thinkOpen, withholdReasoning: withholds)
    }

    func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
    func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
    func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }
}
