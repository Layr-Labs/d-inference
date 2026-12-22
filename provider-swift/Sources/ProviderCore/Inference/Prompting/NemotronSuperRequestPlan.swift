import Foundation
import MLXLMCommon
import MLXLMServer

/// One Super chat request resolved once: reference reasoning controls, the
/// shared tool-choice policy and the response-format instruction. Prompt
/// rendering and output parsing both consume this plan, so they cannot
/// disagree about thinking, tools or structured output.
struct NemotronSuperRequestPlan: Sendable {
    enum Failure: Error, Equatable { case unsupportedControl, tooManyContentParts }

    /// Content parts one request may carry across all its messages, counted
    /// after the response-format instruction is inserted and refused before
    /// any render. The pinned template's cost grows with parts × prompt
    /// length; rendering merges adjacent text parts
    /// (`NemotronSuperPromptContract`), and this bounds what remains.
    static let maximumContentParts = 4096

    /// Messages carry the provider's tool-choice and response-format text.
    let request: OpenAIChatCompletionRequest
    let toolPolicy: ToolChoicePromptPolicy.Prepared
    let controls: NemotronSuperPromptContract.Controls
    /// CBv2 `topLogprobs`: 0 unless the body sets `logprobs: true`
    /// (`EngineV2Translation.topLogprobs`). The upstream request type omits
    /// both fields, so they are read from the raw body.
    let topLogprobs: Int

    /// `formatted` is a request that `MLXOpenAIService` already passed through
    /// `OpenAIResponseFormatSupport.preparedRequest`; otherwise the instruction
    /// is inserted here exactly once. The request must name `modelID`.
    /// `trustsSchemaMetadata` admits the reserved tool-schema marker, as the
    /// generic engine does for coordinator requests: there the coordinator's
    /// authenticated normalizer or this provider's decode inserted it. Local
    /// requests leave it false, so a client-sent marker is refused.
    init(body: Data, formatted: OpenAIChatCompletionRequest? = nil,
         modelID: String = NemotronSuperLocalBinding.modelID, trustsSchemaMetadata: Bool = false) throws {
        let source = try formatted ?? OpenAIResponseFormatSupport.preparedRequest(
            ProviderLoop.decodeOpenAIRequest(body))
        let decoded = ChatTemplateFixes.droppingClientBudgetMarkers(source)
        let contentParts = decoded.messages.reduce(0) { count, message in
            guard case .parts(let parts) = message.content else { return count }
            return count + parts.count
        }
        guard contentParts <= Self.maximumContentParts else { throw Failure.tooManyContentParts }
        let clientStreams: Bool
        (topLogprobs, clientStreams) = try Self.validateWireControls(body: body, request: decoded, modelID: modelID)
        // The client itself streams: the body's own `stream`, as the
        // scheduler reads it. On the coordinator path `formatted` is always
        // a stream; only a client that streams gets its tool calls as
        // fragments (`NemotronSuperLocalOutput`). The existing auto validator
        // must see the same declarations as `NemotronSuperToolGrammar`: a
        // string type inferred for rendering isn't a caller constraint.
        let policy = try ToolChoicePromptPolicy.prepare(decoded,
            modelType: Self.modelType, allowInternalSchemaMetadata: trustsSchemaMetadata
        )
        let declared = policy.mode == .auto && policy.tools?.isEmpty == false && ToolCallSchemaGuard.isEnabled
            ? (try? JSONDecoder().decode(ChatTemplateControls.self, from: body))?.declaredTools : nil
        let prepared = policy.serving(declaredTools: declared, clientStreams: clientStreams,
                                      returnsStrictCallsAsGenerated: false)
        var rendered = decoded
        rendered.messages = prepared.messages
        rendered.tools = prepared.tools
        request = rendered
        toolPolicy = prepared
        controls = try NemotronSuperPromptContract.controls(body: body)
    }

    /// Super's `model_type`.
    static let modelType = "nemotron_h_omni"

    var hasMedia: Bool { MediaIngest.hasMedia(request) }

    /// The request's loop guard, text, image or video alike: the scheduler's
    /// policy (`GenerationLoopGuardPolicy`), so the same model list, exclusions
    /// and `DARKBLOOM_LOOP_GUARD` switch, as one Mac's image and video requests
    /// take it there. `exitThinking`: this request's way out of a repeating
    /// thought (`exitThinking(promptTokens:tokenizer:)`, text only).
    /// `tokenConstraint`: the request's call grammar (`NemotronSuperToolGrammar`),
    /// which keeps the guard but not the exit, as on the scheduler's text path.
    func loopGuard(
        setting: GenerationLoopGuardPolicy.Setting = GenerationLoopGuardPolicy.current,
        exitThinking: GenerationLoopExitThinking? = nil,
        tokenConstraint: (any CBv2TokenConstraint)? = nil
    ) -> GenerationLoopGuard? {
        GenerationLoopGuardPolicy.resolve(modelType: Self.modelType, request: request,
            prepared: toolPolicy, tokenConstraint: tokenConstraint, setting: setting, exitThinking: exitThinking)
    }

    /// The exit for a text request's rendered prompt, as the scheduler's text
    /// path resolves it (`GenerationLoopExitThinkingPolicy`): never with
    /// logprobs, or with media.
    func exitThinking(
        promptTokens: [Int], tokenizer: any MLXLMCommon.Tokenizer,
        setting: GenerationLoopExitThinkingPolicy.Setting = GenerationLoopExitThinkingPolicy.current
    ) -> GenerationLoopExitThinking? {
        guard !hasMedia, nativeReasoningBudget == nil else { return nil }
        return GenerationLoopExitThinkingPolicy.resolve(modelType: Self.modelType, tokenizer: tokenizer,
            promptTokens: promptTokens, logprobs: topLogprobs > 0, setting: setting)
    }

    /// The request the bridge executes, for text and media alike. `translate`
    /// keeps the request's `max_tokens` (nil: the bridge default) and drops
    /// tools and the response format: they are prompt instructions here, and
    /// `NemotronSuperLocalOutput` validates the answer.
    var nativeReasoningBudget: NativeReasoningBudget? {
        controls.reasoningBudgetTokens.map { .init(maximumTokens: $0, family: .nemotronSuper) }
    }

    var bridgeRequest: ChatCompletionRequest {
        MultiModelBatchSchedulerEngine.translate(openAIRequest: request, defaultMaxTokens: 1,
            logprobs: topLogprobs > 0 ? true : nil, topLogprobs: topLogprobs > 0 ? topLogprobs : nil,
            nativeReasoningBudget: nativeReasoningBudget)
    }

    /// Reference prompt for a text request. Media requests are rendered by
    /// their admitted image owner (`imagePromptTokens`, `videoPrompt`), which
    /// also expands placeholders.
    func textPromptTokens(body: Data, templateBytes: Data, tokenizer: any MLXLMCommon.Tokenizer,
        addGenerationPrompt: Bool = true) throws -> [Int] {
        guard !hasMedia else { throw NemotronSuperPromptContract.Failure.unsupportedMedia }
        let tokens = try NemotronSuperPromptContract.render(messages: request.messages, body: body,
            declared: toolPolicy.tools, controls: controls, templateBytes: templateBytes,
            tokenizer: tokenizer, addGenerationPrompt: addGenerationPrompt)
        // Literal `<image>` text would address visual features that do not exist.
        guard !tokens.contains(NemotronSuperPromptContract.imageTokenID) else {
            throw NemotronSuperPromptContract.Failure.unsupportedMedia
        }
        return tokens
    }

    /// Reference prompt for an image request: the same messages, tools and
    /// controls as `textPromptTokens`, then each `<image>` slot expanded with
    /// its image's feature count, in message order.
    func imagePromptTokens(body: Data, templateBytes: Data, tokenizer: any MLXLMCommon.Tokenizer,
        featureCounts: [Int], contextLength: Int) throws -> [Int] {
        try NemotronSuperPromptContract.imagePrompt(messages: request.messages, body: body,
            declared: toolPolicy.tools, controls: controls, templateBytes: templateBytes,
            tokenizer: tokenizer, featureCounts: featureCounts, contextLength: contextLength)
    }

    /// Reference prompt around a request's one video, with the same messages,
    /// tools and controls as `textPromptTokens`.
    func videoPrompt(body: Data, templateBytes: Data, tokenizer: any MLXLMCommon.Tokenizer,
        labels: [String]) throws -> NemotronSuperPromptContract.VideoPrompt {
        try NemotronSuperPromptContract.videoPrompt(messages: request.messages, body: body,
            declared: toolPolicy.tools, controls: controls, templateBytes: templateBytes,
            tokenizer: tokenizer, labels: labels)
    }

    /// Output controls this owner cannot honor are refused rather than ignored:
    /// prefix cache, logit bias, min-p sampler, alternate parsers, and
    /// `top_logprobs` outside OpenAI's 0...20. A JSON response format with
    /// tools is served: the response is then tool calls or a validated JSON
    /// answer. Returns the request's CBv2 `topLogprobs` and the body's own
    /// `stream`.
    private static func validateWireControls(body: Data, request: OpenAIChatCompletionRequest,
                                             modelID: String) throws -> (topLogprobs: Int, clientStreams: Bool) {
        struct Wire: Decodable {
            let logprobs: Bool?
            let top_logprobs: Int?
            let prompt_cache_key: String?
            let n: Int?
            let logit_bias: [String: Double]?
            let stream: Bool?
        }
        let wire = try JSONDecoder().decode(Wire.self, from: body)
        guard request.model == modelID,
            (0 ... 20).contains(wire.top_logprobs ?? 0), wire.prompt_cache_key == nil,
            wire.logit_bias?.isEmpty != false,
            wire.n == nil || wire.n == 1,
            request.minP == nil || request.minP == 0,
            request.toolCallParser == nil, request.reasoningParser == nil
        else { throw Failure.unsupportedControl }
        return (EngineV2Translation.topLogprobs(logprobs: wire.logprobs, topLogprobs: wire.top_logprobs),
                wire.stream == true)
    }
}
