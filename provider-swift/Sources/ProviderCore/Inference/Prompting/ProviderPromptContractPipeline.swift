import Foundation
import MLXLMCommon
import MLXLMServer

enum ProviderPromptContractPipeline {
    struct NormalizedInput: Sendable {
        let messages: [[String: any Sendable]]
        let tools: [[String: any Sendable]]?
        let additionalContext: [String: any Sendable]?
    }
    static func validateNativeControls(_ controls: ChatTemplateControls, modelType: String?) throws {
        try controls.rawMiMoControls.validate(modelType: modelType)
        try FlintRequestPolicy.validateControls(controls, modelType: modelType)
        if GLM5NextPromptPolicy.applies(modelType: modelType) {
            try controls.rawGLM5Controls.validate()
        }
    }
    /// Why `validateNativeControls` refuses `controls`, or nil when it accepts
    /// them. MiMo and Flint refuse only reasoning controls.
    static func nativeControlsRefusal(_ controls: ChatTemplateControls, modelType: String?) -> InferenceRefusalReason? {
        do {
            try validateNativeControls(controls, modelType: modelType)
            return nil
        } catch {
            guard GLM5NextPromptPolicy.applies(modelType: modelType) else { return .unsupportedReasoningControl }
            return controls.rawGLM5Controls.refusalReason ?? .unsupportedReasoningControl
        }
    }
    /// The caller declined reasoning the model still generates. It is never
    /// framed or returned as logprob entries, but it is counted as reasoning.
    static func withholdsReasoning(
        _ request: OpenAIChatCompletionRequest, controls: ChatTemplateControls, modelType: String?
    ) -> Bool {
        FlintRequestPolicy.withholdsReasoning(request, controls: controls, modelType: modelType)
            || GLM5NextPromptPolicy.withholdsReasoning(controls, modelType: modelType)
            || Inkling2PromptContract.withholdsReasoning(request, controls: controls, modelType: modelType)
            || MuseGlimmerRequestPolicy.withholdsReasoning(request, controls: controls, modelType: modelType)
            || declinesReasoning(controls, modelType: modelType)
    }

    /// `reasoning.exclude: true` or `include_reasoning: false`
    /// (`ChatTemplateControls.declinesReasoning`) on every family that does
    /// not read the decline itself (Flint, GLM-5.3 and Inkling 2 do, each with
    /// its own rule): the reasoning is generated as asked, withheld from the
    /// response and counted in `reasoning_tokens` and `completion_tokens`.
    ///
    /// The reasoning is withheld where the provider's stream router reads it:
    /// a native channel, or a `<think>` thought the scheduler splits there for
    /// this (`MultiModelBatchSchedulerEngine.makeEventStream`). GPT-OSS and
    /// Gemma 4 are not covered: the SDK's Harmony and Gemma 4 parsers split
    /// their reasoning after the router, so it is returned as before.
    /// Diffusion Gemma's native channels are covered.
    static func declinesReasoning(_ controls: ChatTemplateControls, modelType: String?) -> Bool {
        guard controls.declinesReasoning, withholdsDeclinedReasoning else { return false }
        let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if type == "gpt_oss" || (type.hasPrefix("gemma") && type != "diffusion_gemma") { return false }
        return modelType != "flint" && !GLM5NextPromptPolicy.applies(modelType: modelType)
            && !Inkling2PromptContract.applies(modelType: modelType)
    }

    /// `DARKBLOOM_DECLINED_REASONING_WITHHOLD=0` (or `false`, `no`, `off`;
    /// read once per process; forwarded by the LaunchAgent) restores the
    /// earlier rule: only Flint, GLM-5.3 and Inkling 2 withhold declined reasoning.
    static let declinedReasoningEnvironmentKey = "DARKBLOOM_DECLINED_REASONING_WITHHOLD"
    static let declinedReasoningInProcess = declinedReasoningEnabled(
        in: ProcessInfo.processInfo.environment)

    static func declinedReasoningEnabled(in environment: [String: String]) -> Bool {
        let raw = environment[declinedReasoningEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var declinedReasoningOverride: Bool?

    static var withholdsDeclinedReasoning: Bool { declinedReasoningOverride ?? declinedReasoningInProcess }

    /// `addGenerationPrompt` false is for load-time template probes only: it
    /// renders the same prompt without the assistant header at its end.
    static func tokenizeProviderBody(
        _ body: Data,
        tokenizer: any MLXLMCommon.Tokenizer,
        modelType: String?,
        addGenerationPrompt: Bool = true
    ) throws -> [Int] {
        if MiMoV26TemplateFix.applies(to: .init(modelType: modelType)) {
            try MiMoV26TemplateFix.validateRawControls(body)
        }
        let decodedRequest = try ProviderLoop.decodeOpenAIRequest(body, modelType: modelType)
        let templateControls = ProviderLoop.extractChatTemplateControls(from: body).resolvingPromptDate()
        let request = try templateControls.restoringOriginalRequest(decodedRequest, modelType: modelType)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        guard addGenerationPrompt else {
            let input = try normalizedInput(prepared: prepared, request: request,
                modelType: modelType, templateControls: templateControls)
            var context = input.additionalContext ?? [:]
            // swift-transformers applies additional context after its own default.
            context["add_generation_prompt"] = false
            return try tokenizer.applyChatTemplate(messages: input.messages,
                tools: input.tools, additionalContext: context)
        }
        return try tokenize(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelType: modelType,
            templateControls: templateControls)
    }


    /// `promptCacheScope` is the request's prefix-cache scope when caching is
    /// enabled for it; nil always takes the unchanged tokenizer path.
    static func tokenize(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        tokenizer: any MLXLMCommon.Tokenizer,
        modelType: String?,
        templateControls: ChatTemplateControls,
        promptCacheScope: String? = nil,
        carriedPromptTokens: SealedPromptTokenCarry? = nil
    ) throws -> [Int] {
        let input = try templateInput(prepared: prepared, request: request,
            modelType: modelType, templateControls: templateControls)
        return try applyingTemplate(input, tokenizer: tokenizer, modelType: modelType,
            promptCacheScope: promptCacheScope, carriedPromptTokens: carriedPromptTokens)
    }

    /// The tokenizer's one chat-template call. A Gemma 4 render that fails on
    /// a tool's schema says so (`Gemma4UnsupportedToolSchema`).
    private static func applyingTemplate(
        _ input: NormalizedInput,
        tokenizer: any MLXLMCommon.Tokenizer,
        modelType: String?,
        promptCacheScope: String?,
        carriedPromptTokens: SealedPromptTokenCarry?
    ) throws -> [Int] {
        do {
            if let promptCacheScope, let caching = tokenizer as? any PromptTokenCaching {
                return try caching.applyChatTemplate(messages: input.messages,
                    tools: input.tools, additionalContext: input.additionalContext,
                    promptCacheScope: promptCacheScope, carriedPromptTokens: carriedPromptTokens)
            }
            return try tokenizer.applyChatTemplate(messages: input.messages,
                tools: input.tools, additionalContext: input.additionalContext)
        } catch {
            throw Gemma4UnsupportedToolSchema.explaining(error, tools: input.tools, modelType: modelType) { tools in
                _ = try tokenizer.applyChatTemplate(messages: input.messages,
                    tools: tools, additionalContext: input.additionalContext)
            }
        }
    }

    /// `normalizedInput` with tools and tool-call arguments in the request's
    /// own JSON order (`TemplateJSONOrder`): what `tokenize` renders.
    static func templateInput(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        modelType: String?,
        templateControls: ChatTemplateControls
    ) throws -> NormalizedInput {
        let input = try normalizedInput(prepared: prepared, request: request,
            modelType: modelType, templateControls: templateControls)
        let ordered = TemplateJSONOrder.apply(messages: input.messages, tools: input.tools,
            additionalContext: input.additionalContext, request: request,
            evidence: templateControls.templateJSON, modelType: modelType,
            dropToolNulls: templateControls.dropsSharedToolNulls(modelType: modelType))
        return NormalizedInput(messages: ordered.messages, tools: ordered.tools,
            additionalContext: ordered.additionalContext)
    }

    /// Where `tokenize`'s time goes: the request's normalization, and the
    /// tokenizer's one chat-template call (the Jinja render and the BPE encode
    /// of its text, inseparable from outside the tokenizer).
    struct PrepTiming: Sendable {
        let normalizeMicroseconds: Int64
        let templateTokenizeMicroseconds: Int64
    }

    /// `tokenize`, the same calls on the same inputs, timed.
    static func tokenizeMeasured(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        tokenizer: any MLXLMCommon.Tokenizer,
        modelType: String?,
        templateControls: ChatTemplateControls,
        promptCacheScope: String? = nil,
        carriedPromptTokens: SealedPromptTokenCarry? = nil
    ) throws -> (tokens: [Int], timing: PrepTiming) {
        func microseconds(_ duration: Duration) -> Int64 {
            let parts = duration.components
            return parts.seconds * 1_000_000 + parts.attoseconds / 1_000_000_000_000
        }
        let started = ContinuousClock.now
        let input = try templateInput(prepared: prepared, request: request,
            modelType: modelType, templateControls: templateControls)
        let normalized = ContinuousClock.now
        let tokens = try applyingTemplate(input, tokenizer: tokenizer, modelType: modelType,
            promptCacheScope: promptCacheScope, carriedPromptTokens: carriedPromptTokens)
        let rendered = ContinuousClock.now
        return (tokens, PrepTiming(normalizeMicroseconds: microseconds(normalized - started),
            templateTokenizeMicroseconds: microseconds(rendered - normalized)))
    }

    /// Exposes the SAME production normalization result. The default path is
    /// byte/ordering-equivalent to tokenize's original inputs. Only the native
    /// decoded-media adapter supplies structured content: it is carried through
    /// the existing history/result ordering before URLs become owned pixels,
    /// never rendered as prompt text or repaired as tool arguments.
    static func normalizedInput(
        prepared input: ToolChoicePromptPolicy.Prepared,
        request rawRequest: OpenAIChatCompletionRequest,
        modelType: String?,
        templateControls: ChatTemplateControls,
        preserveMiMoMediaParts: Bool = false
    ) throws -> NormalizedInput {
        let request = ChatTemplateFixes.droppingClientBudgetMarkers(rawRequest)
        var prepared = input
        prepared.messages = ChatTemplateFixes.droppingClientBudgetMarkers(prepared.messages)
        try validateNativeControls(templateControls, modelType: modelType)
        try FlintRequestPolicy.validate(request, controls: templateControls, modelType: modelType)
        if GLM5NextPromptPolicy.applies(modelType: modelType) {
            guard !preserveMiMoMediaParts else {
                throw MultiModelBatchSchedulerEngineError.multimodalRejected("native media owner required")
            }
            return try GLM5NextPromptPolicy.normalizedTextInput(
                request: request, prepared: prepared, controls: templateControls)
        }
        try MediaIngest.rejectUnsupportedAudio(request,
            modelType: preserveMiMoMediaParts ? modelType : nil)
        try ReasoningEffortPolicy.validate(request, controls: templateControls, modelType: modelType)
        let isMiMo = MiMoV26TemplateFix.applies(to: .init(modelType: modelType))
        if isMiMo { try MiMoV26TemplateFix.validateRequest(request) }
        guard preserveMiMoMediaParts || !MediaIngest.hasAudio(request) else {
            // Text-only token/count callers cannot price audio by dropping its
            // bytes. Exact tokens come from the admitted native media plan.
            throw MultiModelBatchSchedulerEngineError.multimodalRejected("encoded audio requires native media preparation")
        }
        guard !preserveMiMoMediaParts || isMiMo else {
            throw MultiModelBatchSchedulerEngineError.multimodalRejected("native media owner required")
        }
        let gemmaParts = !preserveMiMoMediaParts && GemmaPromptContract.rendersParts(
            request, modelType: modelType, controls: templateControls)
        let inklingParts = !preserveMiMoMediaParts && Inkling2PromptContract.applies(modelType: modelType)
        let messages = prepared.messages.map { message in
            var value = message.templateMessageDict()
            if gemmaParts, let parts = GemmaPromptContract.textParts(of: message) {
                value["content"] = parts
            }
            if inklingParts, let parts = Inkling2PromptContract.textParts(of: message) {
                value["content"] = parts
            }
            if preserveMiMoMediaParts, case .parts(let parts) = message.content {
                value["content"] = parts.map { part -> [String: any Sendable] in
                    switch part {
                    case .text(let text): return ["type":"text", "text":text]
                    case .imageURL(let uri): return ["type":"image_url", "image_url":uri]
                    case .videoURL(let uri): return ["type":"video_url", "video_url":uri]
                    case .inputAudio(let audio):
                        return ["type":"input_audio", "input_audio":["data":audio.data,"format":audio.format.rawValue]]
                    case .unsupported: return ["type":"unsupported"]
                    }
                }
            }
            return value
        }
        let tools = GPTOSSToolSchemaRender.renderedTools(prepared.tools, declared: templateControls.declaredTools,
            modelId: request.model, modelType: modelType)?.map { $0.toolSpec() }
        let context = ChatTemplateFixContext(
            modelId: request.model,
            modelType: modelType, dropToolNulls: templateControls.dropsSharedToolNulls(modelType: modelType))
        let additionalContext: [String: any Sendable]?
        if isMiMo {
            additionalContext = try MiMoV26TemplateFix.additionalContext(request: request, controls: templateControls)
        } else {
            additionalContext = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: request,
                controls: templateControls,
                modelType: modelType,
                hasMedia: MediaIngest.hasMedia(request),
                requiresToolCall: prepared.requiresToolCall)
        }
        return try NormalizedInput(
            messages: ChatTemplateFixes.normalizeMessages(messages, context: context),
            tools: ChatTemplateFixes.normalizeTools(tools, context: context, declared: templateControls.declaredTools),
            additionalContext: additionalContext)
    }
}
